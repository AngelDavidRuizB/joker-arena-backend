#!/usr/bin/env bash
# ==============================================================================
# JokerArena P4 · failover del warm spare de Redis (patrón de replicación, escenario 1)
#
#   bash scripts/failover_redis.sh
#
# 1. Lee del Sentinel cuál es el primario.
# 2. Escribe una clave de prueba en el primario y confirma que la réplica la tiene.
# 3. Detiene el primario (fallo simulado) y mide cuánto tarda Sentinel en promover la réplica.
# 4. Comprueba que la clave sigue existiendo en el nuevo primario (sin pérdida de datos).
# 5. Devuelve el primario original al clúster como réplica del nuevo.
# ==============================================================================
set -u
cd "$(dirname "$0")/.."
COMPOSE="docker compose -f ${COMPOSE_FILE_P4:-docker-compose.p4.yml}"
SENTINEL="jokerarena-redis-sentinel:26379"
MASTER_NAME="jokerarena-master"
KEY="jokerarena:failover:probe"

ok()  { printf '  \033[32m✔\033[0m %s\n' "$1"; }
bad() { printf '  \033[31m✘\033[0m %s\n' "$1"; }
log() { printf '  \033[33m•\033[0m %s\n' "$1"; }

master_addr() {
  $COMPOSE exec -T jokerarena-redis-sentinel redis-cli -p 26379 SENTINEL get-master-addr-by-name "$MASTER_NAME" 2>/dev/null \
    | tr -d '\r' | paste -sd: -
}

echo "1. Estado inicial"
addr=$(master_addr)
[ -n "$addr" ] && ok "Sentinel reporta el primario $addr" || { bad "Sentinel no responde"; exit 1; }
master_host=${addr%%:*}

echo "2. Datos replicados"
$COMPOSE exec -T jokerarena-redis redis-cli SET "$KEY" "antes-del-failover" >/dev/null 2>&1 \
  && ok "clave escrita en el primario" || bad "no se pudo escribir en el primario"
sleep 2
value=$($COMPOSE exec -T jokerarena-redis-replica redis-cli GET "$KEY" 2>/dev/null | tr -d '\r')
[ "$value" = "antes-del-failover" ] && ok "la réplica tiene la clave (replicación en streaming)" \
  || log "la réplica todavía no tiene la clave (puede tardar unos segundos)"

echo "3. Fallo simulado del primario"
start=$(date +%s)
$COMPOSE stop jokerarena-redis >/dev/null 2>&1 && ok "primario detenido ($COMPOSE stop jokerarena-redis)" \
  || { bad "no se pudo detener el primario"; exit 1; }

echo "4. Promoción de la réplica por Sentinel"
new=""
for _ in $(seq 1 60); do
  addr=$(master_addr)
  if [ -n "$addr" ] && [ "${addr%%:*}" != "$master_host" ]; then
    new=${addr%%:*}
    break
  fi
  sleep 1
done
elapsed=$(( $(date +%s) - start ))
if [ -n "$new" ]; then
  ok "nuevo primario $new tras ${elapsed}s (RTO ≈ ${elapsed}s)"
else
  bad "Sentinel no promovió ninguna réplica en 60s"
fi

echo "5. Sin pérdida de datos (RPO)"
value=$($COMPOSE exec -T jokerarena-redis-replica redis-cli GET "$KEY" 2>/dev/null | tr -d '\r')
[ "$value" = "antes-del-failover" ] && ok "la clave sobrevive al failover (RPO = 0 para datos confirmados)" \
  || bad "la clave se perdió en el failover: valor='$value'"

echo "6. Vuelta del nodo original como réplica"
$COMPOSE start jokerarena-redis >/dev/null 2>&1 && ok "primario arrancado de nuevo (Sentinel lo reconfigura como réplica)" \
  || log "no se pudo volver a arrancar el primario"
$COMPOSE exec -T jokerarena-redis-sentinel redis-cli -p 26379 SENTINEL failover "$MASTER_NAME" >/dev/null 2>&1 \
  && ok "failover controlado solicitado para devolver el rol al nodo original (opcional)" \
  || log "no se pudo solicitar el failover controlado"

echo
log "Recuerde que los servicios apuntan a REDIS_URL: si el primario cambia de nodo, hay que"
log "actualizar REDIS_URL (o consumir Sentinel desde el cliente). Ver docs del P4."
