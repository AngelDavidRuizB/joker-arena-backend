#!/usr/bin/env bash
# ==============================================================================
# JokerArena P4 · migración de colas al esquema acotado
#
#   bash scripts/migrate_queues.sh
#
# Las colas del P3 se declaraban sin argumentos. RabbitMQ no permite redeclarar una cola
# con argumentos distintos (PRECONDITION_FAILED), así que si se reutiliza el volumen del
# P3 hay que borrar las colas para que los servicios puedan crearlas con sus límites
# (x-max-length, x-max-length-bytes, x-overflow y DLX).
#
# Borrar una cola descarta los mensajes que tenga pendientes: hágalo con el sistema parado
# o asuma que esos eventos se pierden (la alternativa es arrancar con volúmenes limpios:
# docker compose -f docker-compose.p4.yml down -v).
# ==============================================================================
set -u
cd "$(dirname "$0")/.."
COMPOSE="docker compose -f ${COMPOSE_FILE_P4:-docker-compose.p4.yml}"

QUEUES=(
  "telemetry-ms.events"
  "leaderboard-stats-ms.players"
  "leaderboard-stats-ms.matches"
  "rooms-lobby-ms.game"
  "game-engine-ms.ruleset"
)

ok()  { printf '  \033[32m✔\033[0m %s\n' "$1"; }
log() { printf '  \033[33m•\033[0m %s\n' "$1"; }

echo "Colas del sistema antes de la migración"
$COMPOSE exec -T jokerarena-rabbitmq rabbitmqctl list_queues name messages arguments 2>/dev/null || {
  echo "No se pudo consultar RabbitMQ (¿está levantado el stack?)"; exit 1; }

for q in "${QUEUES[@]}"; do
  if $COMPOSE exec -T jokerarena-rabbitmq rabbitmqctl delete_queue "$q" >/dev/null 2>&1; then
    ok "cola $q eliminada (se recreará con límites)"
  else
    log "cola $q no existía o no se pudo borrar"
  fi
done

echo
echo "Reinicie los consumidores para que declaren las colas acotadas:"
echo "  docker compose -f docker-compose.p4.yml up -d --force-recreate \\"
echo "    jokerarena-telemetry-ms jokerarena-leaderboard-stats-ms jokerarena-rooms-lobby-ms jokerarena-game-engine-ms"
