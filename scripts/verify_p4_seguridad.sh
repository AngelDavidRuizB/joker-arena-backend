#!/usr/bin/env bash
# ==============================================================================
# JokerArena P4 · re-verificación de la seguridad del P3 sobre la topología del P4
# (tarea T8 · responsable: Esteban Andrés Gómez Álvarez)
#
#   bash scripts/verify_p4_seguridad.sh | tee docs/p4/evidencias/seguridad_p4_$(date +%Y%m%d).txt
#
# verify_p4.sh (sección 9) ya revisa el borde. Este script cubre lo que el P4 cambia y que
# podría romper los cinco escenarios del P3:
#   1. Borde: los contenedores nuevos (LB, Prometheus, Sentinel, nodos de RabbitMQ) no
#      publican puertos, y /metrics, /ready y las rutas internas no se alcanzan desde fuera.
#   2. Segmentación: cada contenedor nuevo vive solo en su red y no llega a las demás.
#   3. Rate limit del login atravesando reverse proxy → gateway → balanceador.
#   4. Bloqueo de cuenta, JWKS y cierre de sesión con 2 réplicas del Servicio de Identidad,
#      y el bloqueo replicado en el warm spare de Redis.
#   5. Zero Trust: Reglas rechaza cambios sin token también cuando se entra por el balanceador.
#   6. Los tokens no quedan en los logs del borde, del gateway ni del balanceador.
#
# Requiere el stack del P4 arriba (bash scripts/verify_p4.sh --up). Deja el sistema como
# lo encontró: vuelve el Servicio de Identidad a 1 réplica y borra los bloqueos de prueba.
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
code_of() { c -o /dev/null -w '%{http_code}' "$@"; }
# /api/auth/* admite 10 peticiones/s por IP: las pruebas secuenciales van a ritmo para no
# confundir el límite del gateway (503) con el resultado que se quiere comprobar.
pace() { sleep 0.2; }
json_field() { sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p" | head -1; }
cid() { $COMPOSE ps -q "$1" | head -1; }
# Redes de un contenedor, ordenadas y separadas por espacios.
nets_of() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1" | tr ' ' '\n' | grep . | sort | tr '\n' ' ' | sed 's/ $//'; }
# ¿El servicio $1 resuelve el nombre $2? (getent en Alpine/Debian, nslookup en BusyBox)
resolves() {
  local out
  out=$($COMPOSE exec -T "$1" sh -c "getent hosts $2 2>/dev/null || nslookup $2 2>/dev/null" 2>/dev/null)
  [ "$(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"$out" | grep -vc '^127\.0\.0\.11$')" -ge 1 ]
}
in_net() { # servicio red → ejecuta curl dentro de la red indicada
  local net=$1; shift
  docker run --rm --network "$net" curlimages/curl -s "$@" 2>/dev/null
}
register() { # usuario contraseña → token
  c -X POST "$BASE/api/auth/register" -H 'Content-Type: application/json' \
    -d "{\"user\":\"$1\",\"password\":\"$2\",\"repeat_password\":\"$2\"}" | json_field token
}
redis_primary() { # contenedor de Redis que hoy es primario (cambia tras un failover)
  for n in jokerarena-redis jokerarena-redis-replica; do
    [ "$(docker exec "$n" redis-cli role 2>/dev/null | head -1)" = "master" ] && { echo "$n"; return; }
  done
}

echo "0. Precondiciones"
$COMPOSE config -q && ok "docker-compose.p4.yml es válido" || { bad "compose P4 inválido"; exit 1; }
[ -f "$CA" ] && ok "CA local en $CA" || { bad "falta $CA: corra 'bash scripts/gen_certs.sh'"; exit 1; }
code=$(code_of "$BASE/health")
[ "$code" = "200" ] && ok "https://localhost/health → 200 (stack arriba)" || { bad "https://localhost/health → $code: levante el P4 primero"; exit 1; }
n=$($COMPOSE ps --format '{{.Name}}' | wc -l)
[ "$n" -ge 20 ] && ok "$n contenedores del P4 en ejecución" || warn "solo $n contenedores: ¿está arriba docker-compose.p4.yml?"
player="sec$RANDOM"; playerpw="sec-pass-$RANDOM"
token=$(register "$player" "$playerpw")
[ -n "$token" ] && ok "jugador de prueba registrado ($player)" || { bad "no se pudo registrar un jugador de prueba"; exit 1; }

echo "1. Borde (escenarios 1 y 2) con los contenedores nuevos del P4"
pubs=$(docker ps --format '{{.Names}} {{.Ports}}' | grep '^jokerarena-' | grep -- '->' | awk '{print $1}' | sort -u | tr '\n' ' ')
[ "$pubs" = "jokerarena-reverse-proxy " ] && ok "solo el reverse proxy publica puertos (21 contenedores)" || bad "contenedores con puertos publicados: $pubs"
for p in 9000:balanceador 9090:Prometheus 26379:Sentinel 6379:Redis 5672:RabbitMQ 15672:consola-RabbitMQ 8080:gateway; do
  code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://localhost:${p%%:*}/" 2>/dev/null)
  [ "$code" = "000" ] && ok "puerto ${p%%:*} (${p#*:}) cerrado en el host" || bad "puerto ${p%%:*} (${p#*:}) responde en el host ($code)"
done
body=$(c "$BASE/metrics")
grep -q '^# TYPE' <<<"$body" && bad "https://localhost/metrics expone métricas internas" || ok "https://localhost/metrics no expone métricas internas"
check_route() { # ruta código-esperado descripción [args curl]
  local p=$1 want=$2 what=$3; shift 3
  local got; got=$(code_of "$BASE$p" "$@")
  [ "$got" = "$want" ] && ok "$what: $p → $got" || bad "$what: $p → $got (esperado $want)"
}
AUTH=(-H "Authorization: Bearer $token")
check_route /api/telemetry/matches 200 "telemetría del contrato sigue disponible" "${AUTH[@]}"
check_route /api/telemetry/admin/cluster/snapshot 404 "un jugador no alcanza el monitor por /api/telemetry" "${AUTH[@]}"
check_route /api/telemetry/auth/me 404 "un jugador no alcanza Identidad por /api/telemetry (saltaría el rate limit)" "${AUTH[@]}"
check_route /api/telemetry/metrics 404 "/metrics del balanceador no se publica" "${AUTH[@]}"
check_route /api/telemetry/bot/decide 404 "el Servicio de Oponente no se publica" "${AUTH[@]}"
check_route /admin/cluster/snapshot 403 "el monitor sigue exigiendo rol admin" "${AUTH[@]}"
check_route /admin/liveops/ruleset 401 "LiveOps sin token"

echo "2. Segmentación (escenario 3) de los contenedores nuevos"
expect_nets() { # servicio redes-esperadas
  local id; id=$(cid "$1")
  [ -z "$id" ] && { bad "$1 no está corriendo"; return; }
  local got; got=$(nets_of "$id")
  [ "$got" = "$2" ] && ok "$1 solo en: $got" || bad "$1 está en [$got] (esperado [$2])"
}
expect_nets jokerarena-lb "app-net"
expect_nets jokerarena-prometheus "app-net"
expect_nets jokerarena-redis-replica "redis-net"
expect_nets jokerarena-redis-sentinel "redis-net"
expect_nets jokerarena-rabbitmq "broker-net"
expect_nets jokerarena-rabbitmq-2 "broker-net"
expect_nets jokerarena-rabbitmq-3 "broker-net"
expect_nets jokerarena-gateway "app-net edge-net"
reach() { # servicio control-positivo destinos-prohibidos...
  local svc=$1 good=$2; shift 2
  if ! resolves "$svc" "$good"; then warn "$svc no resolvió su control positivo ($good): no se puede concluir"; return; fi
  ok "$svc resuelve $good (acceso legítimo)"
  for t in "$@"; do
    resolves "$svc" "$t" && bad "$svc resuelve $t (no debería)" || ok "$svc no llega a $t"
  done
}
reach jokerarena-lb jokerarena-gateway jokerarena-postgres jokerarena-redis jokerarena-rabbitmq jokerarena-mongo
reach jokerarena-prometheus jokerarena-lb jokerarena-postgres jokerarena-redis jokerarena-neo4j
reach jokerarena-redis-sentinel jokerarena-redis jokerarena-postgres jokerarena-gateway jokerarena-rabbitmq
reach jokerarena-bot-ai-ms jokerarena-lb jokerarena-postgres jokerarena-redis-replica
for net in app-net broker-net pg-net redis-net mongo-net neo4j-net; do
  [ "$(docker network inspect -f '{{.Internal}}' "$net" 2>/dev/null)" = "true" ] && ok "$net es interna" || bad "$net no existe o no es interna"
done
extra=$(for id in $($COMPOSE ps -q); do nets_of "$id"; echo; done | tr ' ' '\n' | grep . | sort -u \
  | grep -vxE 'edge-net|app-net|broker-net|pg-net|redis-net|mongo-net|neo4j-net' | tr '\n' ' ')
[ -z "$extra" ] && ok "el P4 no agregó redes nuevas (siguen siendo 7)" || bad "redes fuera de la tabla del P3: $extra"

echo "3. Rate limit del login a través de reverse proxy → gateway → balanceador (escenario 4)"
rl="rl$RANDOM"
codes=$(seq 1 60 | xargs -P 30 -I{} curl -s "${TLS[@]}" -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' -d "{\"user\":\"$rl\",\"password\":\"incorrecta-123\"}" "$BASE/api/auth/login")
limited=$(grep -c '^503$' <<<"$codes"); passed=$((60 - limited))
[ "$limited" -ge 1 ] && ok "ráfaga de 60 intentos en paralelo: $passed llegaron al servicio y $limited recibieron 503 (limit_req del gateway)" \
  || bad "ráfaga de 60 intentos: ninguno fue limitado ($(sort <<<"$codes" | uniq -c | tr '\n' ' '))"
rp_ip=$(docker inspect -f '{{with index .NetworkSettings.Networks "edge-net"}}{{.IPAddress}}{{end}}' jokerarena-reverse-proxy 2>/dev/null)
seen=$($COMPOSE logs --no-log-prefix --since 60s jokerarena-gateway 2>/dev/null | grep 'POST /api/auth/login' | awk '{print $1}' | sort -u | tr '\n' ' ')
if [ -n "$seen" ] && ! grep -qw "$rp_ip" <<<"$seen"; then
  ok "el gateway cuenta por la IP del cliente ($seen) y no por la del reverse proxy ($rp_ip)"
else
  warn "IPs vistas por el gateway: [$seen] · reverse proxy: $rp_ip"
fi
sleep 3   # deja recuperar la cuota antes de las pruebas siguientes

echo "4. Identidad con 2 réplicas detrás del balanceador (escenario 4)"
$COMPOSE up -d --no-recreate --scale jokerarena-auth-identity-ms=2 jokerarena-auth-identity-ms >/dev/null 2>&1 \
  && ok "Servicio de Identidad escalado a 2 réplicas" || bad "no se pudo escalar el Servicio de Identidad"
healthy=0
for _ in $(seq 1 45); do
  healthy=0
  for id in $($COMPOSE ps -q jokerarena-auth-identity-ms); do
    [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id")" = "healthy" ] && healthy=$((healthy+1))
  done
  [ "$healthy" -ge 2 ] && break
  sleep 2
done
[ "$healthy" -ge 2 ] && ok "2 réplicas de Identidad healthy" || bad "solo $healthy réplica(s) de Identidad healthy"
sleep 6   # el balanceador re-resuelve el DNS cada 5 s
kids=""
for id in $($COMPOSE ps -q jokerarena-auth-identity-ms); do
  ip=$(docker inspect -f '{{with index .NetworkSettings.Networks "app-net"}}{{.IPAddress}}{{end}}' "$id")
  kids+="$($COMPOSE exec -T jokerarena-lb wget -qO- "http://$ip:8082/.well-known/jwks.json" 2>/dev/null | json_field kid) "
done
nk=$(tr ' ' '\n' <<<"$kids" | grep . | sort -u | wc -l)
[ "$nk" -eq 1 ] && ok "las 2 réplicas publican la misma llave (kid $(awk '{print $1}' <<<"$kids"), volumen compartido)" \
  || bad "las réplicas publican llaves distintas: [$kids]"
t2=$(register "multi$RANDOM" "multi-pass-$RANDOM")
okme=0; for _ in $(seq 1 10); do pace; [ "$(code_of "$BASE/api/auth/me" -H "Authorization: Bearer $t2")" = "200" ] && okme=$((okme+1)); done
[ "$okme" -eq 10 ] && ok "un mismo token es válido en ambas réplicas (10/10 en /api/auth/me)" || bad "solo $okme/10 validaciones del token fueron 200"
code=$(code_of -X POST "$BASE/api/auth/logout" -H "Authorization: Bearer $t2")
revoked=0; for _ in $(seq 1 6); do pace; [ "$(code_of "$BASE/api/auth/me" -H "Authorization: Bearer $t2")" = "401" ] && revoked=$((revoked+1)); done
[ "$code" = "204" ] && [ "$revoked" -eq 6 ] && ok "cierre de sesión ($code) respetado por las 2 réplicas (6/6 → 401; revocación en Redis)" \
  || bad "cierre de sesión → $code; $revoked/6 peticiones posteriores recibieron 401"
lock="lock$RANDOM"; lockpw="lock-pass-$RANDOM"
register "$lock" "$lockpw" >/dev/null
for i in 1 2 3 4 5; do
  pace
  last=$(code_of -X POST "$BASE/api/auth/login" -H 'Content-Type: application/json' -d "{\"user\":\"$lock\",\"password\":\"contrasena-incorrecta\"}")
done
[ "$last" = "423" ] && ok "quinto fallo con 2 réplicas → 423 (el contador es compartido en Redis)" || bad "quinto fallo con 2 réplicas → $last (esperado 423)"
code=$(code_of -X POST "$BASE/api/auth/login" -H 'Content-Type: application/json' -d "{\"user\":\"$lock\",\"password\":\"$lockpw\"}")
[ "$code" = "423" ] && ok "con la contraseña correcta sigue bloqueada → 423" || bad "con la contraseña correcta → $code (esperado 423)"
ups=$($COMPOSE logs --no-log-prefix --since 60s jokerarena-lb 2>/dev/null | grep '"POST /auth/login"' | sed -n 's/.*-> \([0-9.]*:8082\).*/\1/p' | sort -u | wc -l)
[ "$ups" -ge 2 ] && ok "los intentos se repartieron entre $ups réplicas (log del balanceador) y el bloqueo igual se aplicó" \
  || warn "los intentos llegaron a $ups réplica(s) según el log del balanceador"
spare=0
for n in jokerarena-redis jokerarena-redis-replica; do
  [ "$(docker exec "$n" redis-cli EXISTS "auth:lock:$lock" 2>/dev/null)" = "1" ] && spare=$((spare+1))
done
[ "$spare" -eq 2 ] && ok "el bloqueo está en el primario y en el warm spare: un failover de Redis no desbloquea la cuenta" \
  || warn "auth:lock:$lock está en $spare de 2 nodos de Redis"
prim=$(redis_primary)
if [ -n "$prim" ]; then
  docker exec "$prim" redis-cli DEL "auth:lock:$lock" "auth:fail:$lock" "auth:lock:$rl" "auth:fail:$rl" >/dev/null 2>&1
  ok "bloqueos de prueba limpiados en el primario ($prim)"
else
  warn "no se encontró el primario de Redis para limpiar auth:lock:$lock"
fi
$COMPOSE up -d --no-recreate --scale jokerarena-auth-identity-ms=1 jokerarena-auth-identity-ms >/dev/null 2>&1 \
  && ok "Identidad devuelta a 1 réplica (estado canónico)" || warn "no se pudo volver a 1 réplica"

echo "5. Zero Trust en Reglas también a través del balanceador (escenario 5)"
v_before=$(in_net app-net http://jokerarena-liveops-rules-ms:8087/liveops/ruleset | json_field version)
code=$(in_net app-net -o /dev/null -w '%{http_code}' -X PUT http://jokerarena-liveops-rules-ms:8087/liveops/ruleset)
[ "$code" = "401" ] && ok "PUT directo a Reglas sin token desde app-net → 401" || bad "PUT directo sin token → $code (esperado 401)"
code=$(in_net app-net -o /dev/null -w '%{http_code}' -X PUT http://jokerarena-lb:9000/liveops/ruleset)
[ "$code" = "401" ] && ok "PUT a Reglas por el balanceador (saltándose el gateway) sin token → 401" || bad "PUT por el balanceador sin token → $code (esperado 401)"
code=$(in_net app-net -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
  -d '{}' http://jokerarena-lb:9000/liveops/ruleset)
[ "$code" = "403" ] && ok "PUT por el balanceador con token de jugador → 403" || bad "PUT por el balanceador con token de jugador → $code (esperado 403)"
v_after=$(in_net app-net http://jokerarena-liveops-rules-ms:8087/liveops/ruleset | json_field version)
[ -n "$v_before" ] && [ "$v_before" = "$v_after" ] && ok "el ruleset sigue en la versión $v_after (no se creó ninguna versión)" \
  || warn "versión del ruleset antes [$v_before] y después [$v_after]"

echo "6. Los tokens no quedan en los logs (escenarios 1 y 5)"
room=$(c -X POST "$BASE/api/rooms" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{"mode":"bot"}' | json_field room_code)
code=$(code_of -m 3 --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$BASE/ws/$room?token=$token")
[ "$code" = "101" ] && ok "WSS /ws/$room por reverse proxy → gateway → balanceador → 101" || bad "WSS /ws/$room → $code (esperado 101)"
leaks=$($COMPOSE logs --no-log-prefix --since 5m jokerarena-reverse-proxy jokerarena-gateway jokerarena-lb 2>/dev/null | grep -cF "$token")
[ "$leaks" -eq 0 ] && ok "el token del jugador aparece 0 veces en los logs del reverse proxy, el gateway y el balanceador" \
  || bad "el token aparece $leaks veces en los logs"

echo
if [ "$fail" -eq 0 ]; then printf '\033[32mSeguridad del P3 re-asegurada sobre el P4.\033[0m\n'; else printf '\033[31mHay comprobaciones en rojo.\033[0m\n'; fi
exit "$fail"
