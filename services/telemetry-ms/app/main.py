"""telemetry-ms: auditoría mano a mano y estadísticas, alimentadas por eventos de RabbitMQ."""
import logging
import os
from contextlib import asynccontextmanager
from typing import Optional

from fastapi import FastAPI, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, PlainTextResponse

from .consumer import Consumer
from .store import MongoStore

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"), format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("telemetry")
SERVICE = "telemetry-ms"


def create_app(store=None, consumer=None) -> FastAPI:
    @asynccontextmanager
    async def lifespan(app: FastAPI):
        if app.state.store is None:
            app.state.store = MongoStore(os.getenv("MONGO_URL", "mongodb://jokerarena-mongo:27017"))
            try:
                await app.state.store.ensure_indexes()
            except Exception as exc:  # noqa: BLE001 - se crearán cuando Mongo responda (init.js)
                log.warning("no se pudieron crear los índices: %s", exc)
        if app.state.consumer is None and os.getenv("RABBITMQ_URL"):
            app.state.consumer = Consumer(os.environ["RABBITMQ_URL"], os.getenv("RABBITMQ_EXCHANGE", "jokerarena.events"), app.state.store)
            app.state.consumer.start()
        yield
        if app.state.consumer is not None and hasattr(app.state.consumer, "close"):
            await app.state.consumer.close()

    app = FastAPI(title="telemetry-ms", version="2.0.0", lifespan=lifespan)
    app.state.store, app.state.consumer = store, consumer

    @app.exception_handler(RequestValidationError)
    async def invalid(_: Request, exc: RequestValidationError):
        return JSONResponse(status_code=400, content={"error": "invalid_request", "message": str(exc.errors()[0].get("msg", "parámetro inválido"))})

    @app.exception_handler(Exception)
    async def unavailable(_: Request, exc: Exception):
        log.warning("MongoDB no disponible: %s", exc)
        return JSONResponse(status_code=503, content={"error": "store_unavailable", "message": "La base de telemetría no está disponible."})

    @app.get("/hands")
    async def hands(request: Request, match_id: Optional[str] = None, player_id: Optional[str] = None,
                    limit: int = Query(50, ge=1, le=500)):
        return {"hands": await request.app.state.store.list_hands(match_id, player_id, limit)}

    @app.get("/matches")
    async def matches(request: Request, limit: int = Query(20, ge=1, le=200)):
        return {"matches": await request.app.state.store.list_matches(limit)}

    @app.get("/matches/{match_id}")
    async def match(request: Request, match_id: str):
        store = request.app.state.store
        summary = await store.get_match(match_id)
        hands = await store.list_hands(match_id, None, 500)
        if summary is None and not hands:
            return JSONResponse(status_code=404, content={"error": "match_not_found", "message": f"No hay telemetría de la partida {match_id}."})
        return {"match": summary, "hands": hands}

    @app.get("/stats")
    async def stats(request: Request):
        return await request.app.state.store.stats()

    @app.get("/health")
    async def health(request: Request):
        deps = {}
        try:
            await request.app.state.store.ping()
            deps["mongo"] = "ok"
        except Exception:  # noqa: BLE001
            deps["mongo"] = "down"
        c = request.app.state.consumer
        deps["rabbitmq"] = "ok" if c is not None and c.connected else "down"
        status = "ok" if all(v == "ok" for v in deps.values()) else "degraded"
        ingest = c.stats() if c is not None and hasattr(c, "stats") else {}
        return {"status": status, "service": SERVICE, "deps": deps, "ingest": ingest}

    @app.get("/ready")
    async def ready(request: Request):
        """Readiness para el balanceador: 503 si MongoDB (dependencia crítica) está caída."""
        deps = {}
        try:
            await request.app.state.store.ping()
            deps["mongo"] = "ok"
        except Exception:  # noqa: BLE001
            deps["mongo"] = "down"
        c = request.app.state.consumer
        # Sin broker el servicio sigue sirviendo consultas: se reporta degradado, no bloqueado.
        deps["rabbitmq"] = "not-used" if c is None else ("ok" if c.connected else "degraded")
        reasons = ["mongo_down"] if deps["mongo"] == "down" else []
        payload = {
            "status": "not_ready" if reasons else "ready",
            "service": SERVICE,
            "deps": deps,
            "reasons": reasons,
        }
        return JSONResponse(status_code=503 if reasons else 200, content=payload)

    @app.get("/metrics")
    async def metrics(request: Request):
        """Contadores en formato Prometheus (escenario de interoperabilidad del P4)."""
        c = request.app.state.consumer
        stats = c.stats() if c is not None and hasattr(c, "stats") else {}
        connected = 1.0 if (c is not None and c.connected) else 0.0
        limits = stats.get("limits", {})
        lines = [
            "# HELP jokerarena_telemetry_events_processed_total Eventos aplicados a las proyecciones.",
            "# TYPE jokerarena_telemetry_events_processed_total counter",
            f"jokerarena_telemetry_events_processed_total {stats.get('processed', 0)}",
            "# HELP jokerarena_telemetry_events_rejected_total Eventos descartados por contrato (van al DLX).",
            "# TYPE jokerarena_telemetry_events_rejected_total counter",
            f"jokerarena_telemetry_events_rejected_total {stats.get('rejected', 0)}",
            "# HELP jokerarena_telemetry_events_retried_total Eventos reencolados por fallo transitorio.",
            "# TYPE jokerarena_telemetry_events_retried_total counter",
            f"jokerarena_telemetry_events_retried_total {stats.get('retried', 0)}",
            "# HELP jokerarena_telemetry_consumer_connected Consumidor AMQP conectado (1) o no (0).",
            "# TYPE jokerarena_telemetry_consumer_connected gauge",
            f"jokerarena_telemetry_consumer_connected {connected}",
            "# HELP jokerarena_telemetry_queue_max_length Cota de mensajes de la cola consumida.",
            "# TYPE jokerarena_telemetry_queue_max_length gauge",
            f"jokerarena_telemetry_queue_max_length {limits.get('x-max-length', 0)}",
            "# HELP jokerarena_telemetry_queue_max_bytes Cota de bytes de la cola consumida.",
            "# TYPE jokerarena_telemetry_queue_max_bytes gauge",
            f"jokerarena_telemetry_queue_max_bytes {limits.get('x-max-length-bytes', 0)}",
        ]
        return PlainTextResponse("\n".join(lines) + "\n", media_type="text/plain; version=0.0.4")

    return app


app = create_app()
