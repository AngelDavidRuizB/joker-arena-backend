#!/usr/bin/env bash
# ==============================================================================
# JokerArena P4 · verificación del sistema completo
#   bash scripts/verify_p4.sh          verifica un sistema ya levantado
#   bash scripts/verify_p4.sh --up     lo levanta primero (build + wait)
#
# Comprueba, sobre docker-compose.p4.yml:
#   · el balanceador entre el gateway y los servicios y el reparto entre réplicas
#   · el failover del balanceador (una réplica caída no devuelve errores)
#   · /ready devuelve 503 cuando falta una dependencia crítica
#   · las colas de RabbitMQ declaran cota (x-max-length) y DLX
#   · el clúster de RabbitMQ tiene 3 nodos y la réplica de Redis está en streaming
#   · los cinco escenarios de seguridad del P3 siguen cumpliéndose
# ==============================================================================
set -u
cd "$(dirname "$0")/.."
COMPOSE="docker compose -f ${COMPOSE_FILE_P4:-docker-compose.p4.yml}"
BASE="https://localhost"
CA="edge/certs/jokerarena-ca.crt"
fail=0
ok()   { printf '  \033[32m✔\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✘\033[0m %s\n' "$1"; fail=1; }
warn() { printf '  \033[33m•\033[0m %s\n' "$1"; }

TLS=(--cacert "$CA")
curl -V | head -1 | grep -q Schannel && TLS+=(--ssl-no-revoke)
c() { curl -s "${TLS[@]}" "$@"; }

echo "1. Configuración"
if $COMPOSE config -q; then ok "docker-compose.p4.yml es válido"; else bad "compose P4 inválido"; exit 1; fi
[ -f "$CA" ] && ok "CA local en $CA" || { bad "falta $CA: corra 'bash scripts/gen_certs.sh'"; exit 1; }
grep -q 'least_conn' lb/nginx.conf && ok "el balanceador usa least_conn" || bad "lb/nginx.conf sin least_conn"
grep -q 'hash \$uri consistent' lb/nginx.conf && ok "afinidad de sala (hash por URI) en /ws" || bad "falta la afinidad de sala"
grep -q 'proxy_next_upstream' lb/nginx.conf && ok "failover configurado en el balanceador" || bad "falta proxy_next_upstream"

if [ "${1:-}" = "--up" ]; then
  echo "2. Levantando el sistema P4 (la primera vez exige volúmenes limpios: down -v)"
  $COMPOSE up -d --build --wait || bad "algún contenedor no llegó a healthy"
fi

echo "3. Contenedores"
for cont in $($COMPOSE ps --format '{{.Name}}'); do
  st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cont")
  case "$st" in
    *healthy*) [[ "$st" == *unhealthy* ]] && bad "$cont: $st" || ok "$cont: $st";;
    "running "*) warn "$cont: running (sin healthcheck)";;
    *) bad "$cont: $st";;
  esac
done
n=$($COMPOSE ps --format '{{.Name}}' | wc -l)
[ "$n" -ge 20 ] && ok "$n contenedores (P3 + balanceador + réplica de Redis + 2 nodos de RabbitMQ + Prometheus)" \
  || warn "hay $n contenedores: ¿levantó el stack del P4 completo?"

echo "4. Load Balancer (escenario de rendimiento 1)"
ids=$($COMPOSE ps -q jokerarena-lb | wc -l)
[ "$ids" -ge 1 ] && ok "balanceador en ejecución" || bad "el balanceador no está corriendo"
if $COMPOSE exec -T jokerarena-lb wget -qO- http://jokerarena-gateway:8080/health >/dev/null 2>&1; then
  ok "el gateway responde al balanceador (app-net)"
else
  warn "no se pudo consultar el gateway desde el balanceador"
fi
$COMPOSE exec -T jokerarena-lb wget -qO- http://127.0.0.1:9000/ready >/dev/null 2>&1 \
  && ok "el balanceador expone /ready" || bad "el balanceador no responde en /ready"

echo "5. Reparto y failover entre réplicas"
$COMPOSE up -d --scale jokerarena-leaderboard-stats-ms=2 jokerarena-leaderboard-stats-ms >/dev/null 2>&1 \
  && ok "ranking escalado a 2 réplicas (--scale)" || bad "no se pudo escalar el ranking"
sleep 8
ips=$($COMPOSE exec -T jokerarena-lb nslookup jokerarena-leaderboard-stats-ms 2>/dev/null | grep -c 'Address' || true)
[ "${ips:-0}" -ge 3 ] && ok "el DNS de Docker publica $((ips-1)) direcciones del ranking" \
  || warn "el nombre del ranking resolvió en $((ips-1)) dirección(es)"
errors=0
for _ in $(seq 1 20); do
  code=$(c -o /dev/null -w '%{http_code}' "$BASE/api/leaderboard/top?limit=5")
  [ "$code" = "200" ] || errors=$((errors+1))
done
[ "$errors" -eq 0 ] && ok "20 peticiones al ranking por el balanceador sin errores" \
  || bad "$errors/20 peticiones fallaron con el balanceador"
victim=$($COMPOSE ps -q jokerarena-leaderboard-stats-ms | tail -1)
docker kill "$victim" >/dev/null 2>&1 && ok "réplica caída a propósito ($(echo "$victim" | cut -c1-12))" || warn "no se pudo matar la réplica"
sleep 12
errors=0
for _ in $(seq 1 20); do
  code=$(c -o /dev/null -w '%{http_code}' "$BASE/api/leaderboard/top?limit=5")
  [ "$code" = "200" ] || errors=$((errors+1))
done
[ "$errors" -eq 0 ] && ok "failover: 20/20 peticiones correctas con una réplica caída" \
  || bad "failover: $errors/20 peticiones fallaron tras caer una réplica"
# Se devuelve el servicio a una réplica para dejar el stack en su estado canónico.
$COMPOSE up -d --scale jokerarena-leaderboard-stats-ms=1 jokerarena-leaderboard-stats-ms >/dev/null 2>&1 \
  && ok "ranking devuelto a 1 réplica (estado canónico)" || warn "no se pudo volver a 1 réplica"

echo "6. Readiness (503 cuando falta una dependencia crítica)"
# wget devuelve éxito solo con 2xx: sirve como sonda de estado sin parsear cabeceras.
ready_status() { # host:port
  if $COMPOSE exec -T jokerarena-lb wget -qO- "http://$1/ready" >/dev/null 2>&1; then echo 200; else echo 503; fi
}
[ "$(ready_status jokerarena-game-engine-ms:8081)" = "200" ] && ok "motor listo (/ready 200)" || bad "el motor no está listo con todo levantado"
docker stop jokerarena-postgres >/dev/null 2>&1 && ok "PostgreSQL detenido a propósito" || warn "no se pudo detener PostgreSQL"
sleep 2
[ "$(ready_status jokerarena-game-engine-ms:8081)" = "503" ] && ok "sin PostgreSQL el motor responde /ready 503 (deja de recibir tráfico)" \
  || bad "el motor siguió anunciándose listo sin PostgreSQL"
docker start jokerarena-postgres >/dev/null 2>&1
for _ in $(seq 1 30); do
  [ "$(ready_status jokerarena-game-engine-ms:8081)" = "200" ] && break
  sleep 2
done
[ "$(ready_status jokerarena-game-engine-ms:8081)" = "200" ] && ok "el motor vuelve a estar listo al recuperar PostgreSQL" || warn "el motor sigue no-listo (revisar logs)"

echo "7. Colas acotadas (ninguna cola es infinita)"
queues=$($COMPOSE exec -T jokerarena-rabbitmq rabbitmqctl list_queues name arguments 2>/dev/null || true)
if echo "$queues" | grep -q 'x-max-length'; then
  ok "las colas declaran x-max-length"
else
  bad "ninguna cola declara x-max-length (¿volúmenes antiguos? use scripts/migrate_queues.sh)"
fi
echo "$queues" | grep -q 'x-dead-letter-exchange' && ok "las colas declaran dead-letter exchange" \
  || warn "alguna cola no declara DLX"
echo "$queues" | grep -q 'quorum' && ok "hay colas quorum (clúster)" \
  || warn "sin colas quorum: ponga QUEUE_TYPE=quorum para aprovechar el clúster"

echo "8. Clúster de RabbitMQ y replicación de Redis"
status=$($COMPOSE exec -T jokerarena-rabbitmq rabbitmqctl cluster_status --formatter json 2>/dev/null || true)
running=$(echo "$status" | grep -o '"running_nodes":\[[^]]*\]' | tr ',' '\n' | grep -c 'rabbit@' || true)
[ "${running:-0}" -ge 3 ] && ok "clúster de RabbitMQ con $running nodos" \
  || warn "el clúster reporta ${running:-0} nodos en ejecución"
repl=$($COMPOSE exec -T jokerarena-redis-replica redis-cli info replication 2>/dev/null || true)
echo "$repl" | grep -qi 'role:slave\|role:replica' && ok "Redis tiene una réplica configurada" \
  || warn "la réplica de Redis no reporta rol de réplica"
echo "$repl" | grep -q 'master_link_status:up' && ok "la réplica está sincronizada con el primario" \
  || warn "la réplica no está sincronizada (master_link_status distinto de up)"
$COMPOSE exec -T jokerarena-redis-sentinel redis-cli -p 26379 SENTINEL get-master-addr-by-name jokerarena-master 2>/dev/null | grep -q . \
  && ok "Sentinel conoce el primario (failover disponible)" || warn "Sentinel no responde"

echo "9. Seguridad del P3 re-asegurada sobre la topología P4"
r=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://localhost/api/leaderboard/top)
[[ "$r" == "301 https://"* ]] && ok "el puerto 80 redirige a HTTPS ($r)" || bad "el puerto 80 no redirige ($r)"
code=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://localhost:8080/health)
[ "$code" = "000" ] && ok "el gateway no está expuesto en el host" || bad "el 8080 responde ($code)"
pubs=$(docker ps --format '{{.Names}} {{.Ports}}' | grep '^jokerarena-' | grep -- '->' | awk '{print $1}' | sort -u | tr '\n' ' ')
[ "$pubs" = "jokerarena-reverse-proxy " ] && ok "solo el reverse proxy publica puertos" || bad "puertos publicados: $pubs"
hdr=$(c -I "$BASE/api/leaderboard/top?limit=1")
grep -qi '^strict-transport-security:' <<<"$hdr" && ok "HSTS presente" || bad "falta HSTS"
grep -qi '^server: nginx/' <<<"$hdr" && bad "la cabecera Server revela la versión" || ok "la cabecera Server no revela la versión"
code=$(c -o /dev/null -w '%{http_code}' "$BASE/admin/liveops/ruleset")
[ "$code" = "401" ] && ok "LiveOps rechaza cambios sin token ($code)" || warn "LiveOps respondió $code sin token"

echo "10. Interoperabilidad: Prometheus recolecta los /metrics"
prom_query() { # consulta
  $COMPOSE exec -T jokerarena-prometheus wget -qO- "http://127.0.0.1:9090/api/v1/query?query=$1" 2>/dev/null || true
}
up=""
for _ in $(seq 1 15); do
  up=$(prom_query 'up')
  echo "$up" | grep -q '"value"' && break
  sleep 2
done
if [ -n "$up" ]; then
  ok "Prometheus responde y tiene series de 'up'"
  down=$(prom_query 'up==0')
  echo "$down" | grep -q '"result":\[\]' && ok "todas las dianas de /metrics están arriba" \
    || warn "alguna diana de Prometheus está caída (revise prometheus/prometheus.yml)"
  metric=$(prom_query 'jokerarena_engine_active_rooms')
  echo "$metric" | grep -q 'jokerarena_engine_active_rooms' && ok "Prometheus ve las métricas del motor (formato estándar)" \
    || warn "el motor aún no aparece en Prometheus"
else
  warn "Prometheus no responde (¿está levantado el stack del P4?)"
fi

echo
if [ "$fail" -eq 0 ]; then printf '\033[32mTodo correcto (P4).\033[0m\n'; else printf '\033[31mHay comprobaciones en rojo.\033[0m\n'; fi
exit "$fail"
