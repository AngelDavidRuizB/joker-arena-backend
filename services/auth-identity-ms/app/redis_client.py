"""Cliente Redis con descubrimiento de primario (Prototipo 4 · patrón de replicación).

Si ``REDIS_SENTINELS`` está definido (``host:port,host:port``), el cliente le pregunta al
Sentinel quién es el primario y vuelve a preguntarlo cuando la conexión falla: así la
promoción de la réplica (warm spare) no requiere reiniciar los servicios ni cambiar
``REDIS_URL``. Sin esa variable se usa ``REDIS_URL`` tal cual, como en el Prototipo 3.
"""
import os
from typing import List, Tuple

import redis.asyncio as aioredis


def _sentinels_from_env() -> List[Tuple[str, int]]:
    raw = (os.getenv("REDIS_SENTINELS") or "").strip()
    if not raw:
        return []
    out: List[Tuple[str, int]] = []
    for item in raw.split(","):
        item = item.strip()
        if not item:
            continue
        host, _, port = item.partition(":")
        try:
            out.append((host, int(port or "6379")))
        except ValueError:
            continue
    return out


def master_name() -> str:
    return os.getenv("REDIS_MASTER_NAME", "jokerarena-master")


def create_redis(url: str, socket_timeout: float = 2.0):
    """Devuelve un cliente apuntando al primario vigente (Sentinel si está configurado)."""
    sentinels = _sentinels_from_env()
    if sentinels:
        from redis.asyncio.sentinel import Sentinel

        sentinel = Sentinel(sentinels, socket_connect_timeout=socket_timeout, socket_timeout=socket_timeout)
        return sentinel.master_for(master_name(), socket_connect_timeout=socket_timeout, socket_timeout=socket_timeout)
    return aioredis.from_url(url, socket_connect_timeout=socket_timeout, socket_timeout=socket_timeout)
