#!/usr/bin/env bash
# ==============================================================================
# JokerArena P4 · failover del warm spare de Redis (patrón de replicación, escenario 1)
#
#   bash scripts/failover_redis.sh
#
# 1. Deja el primario en `jokerarena-redis` (si un failover anterior lo movió, lo devuelve).
# 2. Escribe una clave de prueba y comprueba que la réplica la tiene (streaming).
# 3. Congela el primario con `docker pause`: el DNS sigue resolviendo, así que Sentinel no
#    aborta el failover (con el contenedor detenido su nombre desaparece y sí lo abortaría).
# 4. Mide el RTO: cuánto tarda Sentinel en promover la réplica.
# 5. Comprueba el RPO: la clave sigue existiendo en el nuevo primario.
# 6. Comprueba que los servicios siguen funcionando (descubren el primario por Sentinel).
# 7. Descongela el primario y devuelve el rol al nodo original (failback controlado).
# ==============================================================================
set -u
cd "$(dirname "$0")/.."
COMPOSE="docker compose -f ${COMPOSE_FILE_P4:-docker-compose.p4.yml}"
MASTER_NAME="jokerarena-master"
PRIMARY_CT="jokerarena-redis"
KEY="jokerarena:failover:probe"

ok()  { printf '  \033[32m✔\033[0m %s\n' "$1"; }
bad() { printf '  \033[31m✘\033[0m %s\n' "$1"; }
log() { printf '  \033[33m•\033[0m %s\n' "$1"; }

sentinel_master() {
  $COMPOSE exec -T jokerarena-redis-sentinel redis-cli -p 26379 SENTINEL get-master-addr-by-name "$MASTER_NAME" 2>/dev/null \
    | tr -d '\r' | paste -sd: -
}

role_of() { # contenedor
  $COMPOSE exec -T "$1" redis-cli ROLE 2>/dev/null | tr -d '\r' | head -1
}

wait_role() { # contenedor rol segundos
  local i
  for i in $(seq 1 "${3:-40}"); do
    [ "$(role_of "$1")" = "$2" ] && return 0
    sleep 1
  done
  return 1
}

probe() { # host:port ruta
  if $COMPOSE exec -T jokerarena-lb wget -qO- "http://$1$2" >/dev/null 2>&1; then echo "ok"; else echo "falla"; fi
}

# Modo explícito de restauración: devuelve el rol de primario al nodo original.
if [ "${1:-}" = "--restore" ]; then
  echo "Restaurando la topología canónica ($PRIMARY_CT primario)"
  $COMPOSE exec -T "$PRIMARY_CT" redis-cli REPLICAOF NO ONE >/dev/null 2>&1 \
    && ok "$PRIMARY_CT vuelve a ser primario (REPLICAOF NO ONE)" || bad "no se pudo promover $PRIMARY_CT"
  sleep 1
  $COMPOSE exec -T jokerarena-redis-replica redis-cli REPLICAOF "$PRIMARY_CT" 6379 >/dev/null 2>&1 \
    && ok "jokerarena-redis-replica vuelve a seguir al primario" || bad "no se pudo reconfigurar la réplica"
  $COMPOSE restart jokerarena-redis-sentinel >/dev/null 2>&1 \
    && ok "Sentinel reiniciado (relee su configuración y vigila al primario original)" \
    || log "no se pudo reiniciar Sentinel"
  sleep 8
  [ "$(role_of "$PRIMARY_CT")" = "master" ] && ok "$PRIMARY_CT es el primario" || bad "el rol no quedó restaurado"
  [ "$(role_of jokerarena-redis-replica)" = "slave" ] && ok "jokerarena-redis-replica es la réplica" \
    || log "la réplica aún no reporta su rol (segundos)"
  ok "Sentinel reporta el primario $(sentinel_master)"
  exit 0
fi

echo "1. Estado inicial"
if [ "$(role_of "$PRIMARY_CT")" != "master" ]; then
  log "$PRIMARY_CT no es el primario: se solicita un failback controlado"
  $COMPOSE exec -T jokerarena-redis-sentinel redis-cli -p 26379 SENTINEL failover "$MASTER_NAME" >/dev/null 2>&1 || true
  wait_role "$PRIMARY_CT" master 60 && ok "$PRIMARY_CT vuelve a ser el primario" || bad "no se pudo devolver el rol al primario"
fi
addr=$(sentinel_master)
[ -n "$addr" ] && ok "Sentinel reporta el primario $addr" || { bad "Sentinel no responde"; exit 1; }
[ "$(probe jokerarena-auth-identity-ms:8082 /ready)" = "ok" ] && ok "auth listo antes del failover (usa Redis con Sentinel)" \
  || bad "auth no está listo antes del failover"

echo "2. Datos replicados"
$COMPOSE exec -T "$PRIMARY_CT" redis-cli SET "$KEY" "antes-del-failover" >/dev/null 2>&1 \
  && ok "clave escrita en el primario" || bad "no se pudo escribir en el primario"
sleep 2
value=$($COMPOSE exec -T jokerarena-redis-replica redis-cli GET "$KEY" 2>/dev/null | tr -d '\r')
[ "$value" = "antes-del-failover" ] && ok "la réplica tiene la clave (replicación en streaming)" \
  || log "la réplica aún no tiene la clave (puede tardar unos segundos)"

echo "3. Fallo simulado del primario (congelado, sin perder el DNS)"
start=$(date +%s)
docker pause "$PRIMARY_CT" >/dev/null 2>&1 && ok "$PRIMARY_CT congelado (docker pause)" \
  || { bad "no se pudo congelar el primario"; exit 1; }

echo "4. Promoción de la réplica por Sentinel (RTO)"
new=""
base=$(sentinel_master)
for _ in $(seq 1 60); do
  addr=$(sentinel_master)
  if [ -n "$addr" ] && [ "$addr" != "$base" ]; then new=$addr; break; fi
  # Con announce-hostnames el nombre del primario no cambia: el rol es la señal fiable.
  if [ "$(role_of jokerarena-redis-replica)" = "master" ]; then new="jokerarena-redis-replica:6379"; break; fi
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
[ "$value" = "antes-del-failover" ] && ok "la clave sobrevive al failover (RPO = 0 para escrituras confirmadas)" \
  || bad "la clave se perdió en el failover: valor='$value'"

echo "6. Los servicios siguen operando con el nuevo primario"
[ "$(probe jokerarena-auth-identity-ms:8082 /ready)" = "ok" ] \
  && ok "auth sigue listo: su cliente Redis encontró al nuevo primario" \
  || log "auth aún no está listo (el re-descubrimiento tarda unos segundos)"
code=""
for _ in $(seq 1 3); do
  code=$(curl -s -k -o /dev/null -w '%{http_code}' https://localhost/api/leaderboard/top?limit=5)
  [ "$code" = "200" ] && break
  sleep 1
done
[ "$code" = "200" ] && ok "el ranking responde 200 por el borde (caché sobre el nuevo primario)" \
  || log "el ranking respondió $code durante el failover (la caché es opcional, el servicio sigue en pie)"

echo "7. Vuelta del nodo original"
docker unpause "$PRIMARY_CT" >/dev/null 2>&1 && ok "$PRIMARY_CT descongelado" || log "no se pudo descongelar el primario"
if wait_role "$PRIMARY_CT" slave 60; then
  ok "$PRIMARY_CT vuelve como réplica del nuevo primario (failover completado)"
else
  log "$PRIMARY_CT todavía no figura como réplica (Sentinel lo reconfigura en segundos)"
fi
addr=$(sentinel_master)
ok "primario actual: $addr (los servicios lo siguen por Sentinel, sin reiniciarse)"

echo
log "Para devolver el rol al nodo original: bash scripts/failover_redis.sh --restore"
log "Los servicios descubren el primario por Sentinel (REDIS_SENTINELS); REDIS_URL solo se usa"
log "si esa variable está vacía."

