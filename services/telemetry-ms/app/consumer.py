"""Consumidor RabbitMQ (cola telemetry-ms.events) con reconexión automática y cola acotada.

Prototipo 4: la cola declara un límite explícito (x-max-length / x-max-length-bytes) y una
política de desborde, y los mensajes rechazados por el contrato van a un *dead-letter
exchange* en lugar de perderse. Así un consumidor detenido no llena el disco del broker.
"""
import asyncio
import json
import logging
import os
from typing import Optional

import aio_pika

from .projector import InvalidEvent, project
from .store import TelemetryStore

log = logging.getLogger("telemetry.consumer")
QUEUE = os.getenv("TELEMETRY_QUEUE", "telemetry-ms.events")
BINDINGS = ("game.#", "lobby.room.created")
DLX = os.getenv("EVENTS_DLX", "jokerarena.events.dlx")


def queue_arguments() -> dict:
    """Argumentos de la cola: cota de mensajes y de bytes, política de desborde y DLX."""
    args = {
        "x-max-length": int(os.getenv("QUEUE_MAX_LENGTH", "50000")),
        "x-max-length-bytes": int(os.getenv("QUEUE_MAX_BYTES", str(64 * 1024 * 1024))),
        "x-overflow": os.getenv("QUEUE_OVERFLOW", "drop-head"),
        "x-dead-letter-exchange": DLX,
    }
    if os.getenv("QUEUE_TYPE", "classic").strip().lower() == "quorum":
        args["x-queue-type"] = "quorum"
    return args



class Consumer:
    def __init__(self, url: str, exchange: str, store: TelemetryStore):
        self.url, self.exchange, self.store = url, exchange, store
        self._conn: Optional[aio_pika.abc.AbstractRobustConnection] = None
        # Referencias fuertes: aio_pika solo restaura tras una reconexión los canales y colas
        # que siguen vivos; con variables locales el consumidor se pierde sin ningún error.
        self._channel: Optional[aio_pika.abc.AbstractRobustChannel] = None
        self._exchange: Optional[aio_pika.abc.AbstractRobustExchange] = None
        self._queue: Optional[aio_pika.abc.AbstractRobustQueue] = None
        self._task: Optional[asyncio.Task] = None
        # Contadores de backpressure: se publican en /metrics y en /health.
        self.processed = 0
        self.rejected = 0
        self.retried = 0

    @property
    def connected(self) -> bool:
        return (self._conn is not None and not self._conn.is_closed
                and self._channel is not None and not self._channel.is_closed and self._queue is not None)

    def stats(self) -> dict:
        return {
            "queue": QUEUE,
            "processed": self.processed,
            "rejected": self.rejected,
            "retried": self.retried,
            "limits": queue_arguments(),
        }

    def start(self) -> None:
        self._task = asyncio.create_task(self._run())

    async def _run(self) -> None:
        delay = 1
        while True:
            try:
                self._conn = await aio_pika.connect_robust(self.url, timeout=5)
                self._channel = await self._conn.channel()
                await self._channel.set_qos(prefetch_count=20)
                self._exchange = await self._channel.declare_exchange(self.exchange, aio_pika.ExchangeType.TOPIC, durable=True)
                # Los mensajes fuera de contrato no se pierden: quedan en la cola de descarte.
                await self._channel.declare_exchange(DLX, aio_pika.ExchangeType.TOPIC, durable=True)
                self._queue = await self._channel.declare_queue(QUEUE, durable=True, arguments=queue_arguments())
                for key in BINDINGS:
                    await self._queue.bind(self._exchange, key)
                await self._queue.consume(self._on_message)
                log.info("consumiendo %s (%s) con límites %s", QUEUE, ", ".join(BINDINGS), queue_arguments())
                return
            except Exception as exc:  # noqa: BLE001 - el broker puede tardar en arrancar
                log.warning("RabbitMQ no disponible (%s); reintento en %ss", exc, delay)
                await asyncio.sleep(delay)
                delay = min(delay * 2, 15)

    async def _on_message(self, message: aio_pika.abc.AbstractIncomingMessage) -> None:
        try:
            envelope = json.loads(message.body)
            result = await project(self.store, envelope)
            self.processed += 1
            log.info("%s %s (%s)", result, envelope.get("type"), envelope.get("event_id"))
            await message.ack()
        except (json.JSONDecodeError, InvalidEvent) as exc:
            self.rejected += 1
            log.error("mensaje descartado: %s", exc)
            await message.reject(requeue=False)  # va al DLX
        except Exception as exc:  # noqa: BLE001 - Mongo caído: reintentar
            self.retried += 1
            log.warning("fallo transitorio (%s): se reintenta", exc)
            await asyncio.sleep(2)
            await message.nack(requeue=True)

    async def close(self) -> None:
        if self._task:
            self._task.cancel()
        if self._conn:
            await self._conn.close()
