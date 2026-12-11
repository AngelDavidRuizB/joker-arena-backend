using System.Text;
using System.Text.Json;
using RabbitMQ.Client;
using RabbitMQ.Client.Events;

namespace RoomsLobby;

/// <summary>
/// Publica lobby.room.created y consume game.match.started / game.match.ended
/// (cola rooms-lobby-ms.game). Se reconecta solo; sin broker el lobby sigue respondiendo HTTP.
/// Prototipo 4: la cola declara un límite explícito y un DLX, así no crece sin cota.
/// </summary>
public sealed class EventBus : BackgroundService
{
    public const string Exchange = "jokerarena.events";
    public const string Queue = "rooms-lobby-ms.game";
    public static readonly string Dlx = Environment.GetEnvironmentVariable("EVENTS_DLX") ?? "jokerarena.events.dlx";
    private readonly string _url;
    private readonly IServiceProvider _sp;
    private readonly ILogger<EventBus> _log;
    private IConnection? _conn;
    private IModel? _pub;
    private readonly object _lock = new();
    private long _processed;
    private long _rejected;
    private long _retried;

    public EventBus(IConfiguration cfg, IServiceProvider sp, ILogger<EventBus> log)
    {
        _url = cfg["RABBITMQ_URL"] ?? "";
        _sp = sp;
        _log = log;
    }

    public bool Connected => _conn is { IsOpen: true };

    /// <summary>Argumentos de la cola: cota de mensajes y bytes, desborde y DLX (cola acotada).</summary>
    public static Dictionary<string, object> QueueArguments()
    {
        var args = new Dictionary<string, object>
        {
            ["x-max-length"] = EnvInt("QUEUE_MAX_LENGTH", 50_000),
            ["x-max-length-bytes"] = EnvInt("QUEUE_MAX_BYTES", 64 * 1024 * 1024),
            ["x-overflow"] = Environment.GetEnvironmentVariable("QUEUE_OVERFLOW") ?? "drop-head",
            ["x-dead-letter-exchange"] = Dlx,
        };
        if ((Environment.GetEnvironmentVariable("QUEUE_TYPE") ?? "classic").ToLowerInvariant() == "quorum")
            args["x-queue-type"] = "quorum";
        return args;
    }

    private static int EnvInt(string name, int fallback) =>
        int.TryParse(Environment.GetEnvironmentVariable(name), out var v) && v > 0 ? v : fallback;

    /// <summary>Contadores de ingesta publicados en /health y /metrics.</summary>
    public object Stats() => new
    {
        queue = Queue,
        processed = Interlocked.Read(ref _processed),
        rejected = Interlocked.Read(ref _rejected),
        retried = Interlocked.Read(ref _retried),
        limits = QueueArguments(),
    };

    /// <summary>Eventos aplicados correctamente.</summary>
    public long Processed => Interlocked.Read(ref _processed);

    /// <summary>Mensajes descartados por no cumplir el contrato (van al DLX).</summary>
    public long Rejected => Interlocked.Read(ref _rejected);

    /// <summary>Mensajes reencolados por fallo transitorio.</summary>
    public long Retried => Interlocked.Read(ref _retried);

    public void Publish(string routingKey, object payload)
    {
        var envelope = new Dictionary<string, object>
        {
            ["event_id"] = Guid.NewGuid().ToString(),
            ["type"] = routingKey,
            ["version"] = 1,
            ["occurred_at"] = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ"),
            ["producer"] = "rooms-lobby-ms",
            ["payload"] = payload,
        };
        try
        {
            lock (_lock)
            {
                if (_pub is not { IsOpen: true }) { _log.LogWarning("evento {Key} no publicado: broker no conectado", routingKey); return; }
                var props = _pub.CreateBasicProperties();
                props.ContentType = "application/json";
                props.DeliveryMode = 2;
                _pub.BasicPublish(Exchange, routingKey, props, JsonSerializer.SerializeToUtf8Bytes(envelope));
            }
        }
        catch (Exception ex) { _log.LogError(ex, "no se pudo publicar {Key}", routingKey); }
    }

    protected override async Task ExecuteAsync(CancellationToken stop)
    {
        if (string.IsNullOrEmpty(_url)) { _log.LogWarning("RABBITMQ_URL vacío: eventos deshabilitados"); return; }
        var delay = 1;
        while (!stop.IsCancellationRequested)
        {
            try
            {
                var factory = new ConnectionFactory { Uri = new Uri(_url), DispatchConsumersAsync = true, AutomaticRecoveryEnabled = true };
                _conn = factory.CreateConnection("rooms-lobby-ms");
                lock (_lock)
                {
                    _pub = _conn.CreateModel();
                    _pub.ExchangeDeclare(Exchange, ExchangeType.Topic, durable: true);
                    _pub.ExchangeDeclare(Dlx, ExchangeType.Topic, durable: true);
                }
                var sub = _conn.CreateModel();
                sub.ExchangeDeclare(Dlx, ExchangeType.Topic, durable: true);
                sub.QueueDeclare(Queue, durable: true, exclusive: false, autoDelete: false, arguments: QueueArguments());
                sub.QueueBind(Queue, Exchange, "game.match.started");
                sub.QueueBind(Queue, Exchange, "game.match.ended");
                sub.BasicQos(0, 10, false);
                var consumer = new AsyncEventingBasicConsumer(sub);
                consumer.Received += async (_, ea) => await Handle(sub, ea);
                sub.BasicConsume(Queue, autoAck: false, consumer);
                _log.LogInformation("RabbitMQ conectado: consumiendo {Queue}", Queue);
                delay = 1;
                while (!stop.IsCancellationRequested && _conn.IsOpen) await Task.Delay(1000, stop);
            }
            catch (OperationCanceledException) { break; }
            catch (Exception ex)
            {
                _log.LogWarning("RabbitMQ no disponible ({Msg}); reintento en {Delay}s", ex.Message, delay);
                try { await Task.Delay(TimeSpan.FromSeconds(delay), stop); } catch (OperationCanceledException) { break; }
                delay = Math.Min(delay * 2, 15);
            }
        }
    }

    private async Task Handle(IModel ch, BasicDeliverEventArgs ea)
    {
        try
        {
            using var doc = JsonDocument.Parse(Encoding.UTF8.GetString(ea.Body.ToArray()));
            var type = doc.RootElement.GetProperty("type").GetString() ?? "";
            var code = doc.RootElement.GetProperty("payload").GetProperty("room_code").GetString() ?? "";
            using var scope = _sp.CreateScope();
            var repo = scope.ServiceProvider.GetRequiredService<IRoomRepository>();
            var room = await repo.GetAsync(code, CancellationToken.None);
            var next = room is null ? null : RoomRules.NextStatus(room.Status, type);
            if (next is not null)
            {
                await repo.UpdateStatusAsync(code, next, CancellationToken.None);
                _log.LogInformation("sala {Code}: {From} -> {To} ({Type})", code, room!.Status, next, type);
            }
            ch.BasicAck(ea.DeliveryTag, false);
            Interlocked.Increment(ref _processed);
        }
        catch (Exception ex) when (ex is JsonException or KeyNotFoundException or InvalidOperationException)
        {
            _log.LogError("mensaje descartado (fuera de contrato): {Msg}", ex.Message);
            Interlocked.Increment(ref _rejected);
            ch.BasicNack(ea.DeliveryTag, false, false);
        }
        catch (Exception ex)
        {
            _log.LogWarning("fallo transitorio procesando evento: {Msg}", ex.Message);
            Interlocked.Increment(ref _retried);
            await Task.Delay(2000);
            ch.BasicNack(ea.DeliveryTag, false, true);
        }
    }

    public override void Dispose()
    {
        try { _pub?.Close(); _conn?.Close(); } catch { /* ya cerrado */ }
        base.Dispose();
    }
}
