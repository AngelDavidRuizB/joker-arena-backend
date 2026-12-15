# Guion de sustentación — Prototipo 4 (martes 15 de diciembre de 2026)

**Proyecto:** JokerArena: Multiverse Poker Engine · Equipo 2b · Arquitectura de Software 2026-II (UNAL)
**Artefacto:** `docs/p4/p4_2b.pdf` (34 páginas) · fuente `docs/p4/p4_2b.md`
**Duración sugerida:** 15–20 min de presentación + preguntas.

---

## 0. Preparación (hacer la noche anterior o 30 min antes)

1. Backend en la rama del P4 y limpio:
   ```bash
   git checkout feat/p4-reliability && git pull
   ```
2. Certificados y `.env` al día:
   ```bash
   cp .env.example .env        # si no existe; completar contraseñas
   bash scripts/gen_certs.sh
   ```
3. Como el P4 declara las colas como **quorum** y acotadas, la primera vez exige volúmenes limpios
   (si ya venía del P3 o de una corrida con colas `classic`, `migrate_queues.sh` o `down -v`):
   ```bash
   docker compose -f docker-compose.p4.yml down -v
   docker compose -f docker-compose.p4.yml up -d --build --wait
   ```
4. Frontend (en su carpeta, después del backend):
   ```bash
   cd ../joker-arena-frontend && docker compose up -d --build --wait
   ```
5. Deje abiertas dos terminales (backend y frontend) y una pestaña con `https://localhost`.

---

## 1. Guion minuto a minuto

| Min | Qué mostrar | Cómo |
|---|---|---|
| 0–2 | **Qué es el P4** | El P3 (seguro) se rediseña para rendimiento y confiabilidad: 21 contenedores con `docker-compose.p4.yml`; se conservan los 5 escenarios de seguridad. |
| 2–4 | **Vista C&C y Despliegue** | Abrir `docs/p4/p4_2b.pdf` §3.1–§3.2 (o `docs/p4/diagramas/*.png`): Reverse Proxy → Gateway → **Balanceador** → réplicas; réplica Redis + Sentinel; 3 nodos RabbitMQ; Prometheus. |
| 4–7 | **Rendimiento 1 · Load Balancer** | `docker compose -f docker-compose.p4.yml up -d --scale jokerarena-leaderboard-stats-ms=3 jokerarena-leaderboard-stats-ms`; luego `docker compose -f docker-compose.p4.yml logs --tail=20 jokerarena-lb` tras navegar por el ranking: el log muestra `-> $upstream_addr` repartiendo entre réplicas. Resultados en §4.2 del PDF (1 vs 2 vs 3 réplicas, failover, rodilla). |
| 7–9 | **Rendimiento 2 · Cache-Aside + colas acotadas** | Enseñar `perf/http/resultados/20261214-1904-rodilla/tablas_rodilla.md` (con caché vs sin caché: la caché multiplica ×6,3 la capacidad; sin caché el cuello es Neo4j) y las colas con `x-max-length`/DLX (`rabbitmqctl list_queues name arguments`). |
| 9–11 | **Confiabilidad 1 · Redis Warm Spare** | `bash scripts/failover_redis.sh` (mide RTO≈6 s y RPO=0; `--restore` deja el estado inicial). Si no hay tiempo: mostrar `docs/p4/evidencias/` y §4.3.1 del PDF. |
| 11–13 | **Confiabilidad 2 y 3 · Service Discovery + Clúster** | `docker compose -f docker-compose.p4.yml up -d --scale jokerarena-leaderboard-stats-ms=2 jokerarena-leaderboard-stats-ms` y `docker exec jokerarena-lb nslookup jokerarena-leaderboard-stats-ms` (2 IPs, el LB las descubre en ≤5 s). `docker exec jokerarena-rabbitmq rabbitmqctl cluster_status` → 3 nodos. `rabbitmqctl list_queues name arguments` → `x-queue-type: quorum` (el P4 inyecta `QUEUE_TYPE=quorum`). |
| 13–15 | **Confiabilidad 4 · Circuit Breaker** | `docker stop jokerarena-bot-ai-ms`, jugar una mano: el motor sigue respondiendo con su bot local; el `/metrics` del motor muestra `jokerarena_engine_circuit_breaker_state{dependency="bot-ai-ms"}`; `docker start jokerarena-bot-ai-ms` y el breaker se cierra solo. |
| 15–17 | **Interoperabilidad** | `docker exec jokerarena-prometheus wget -qO- 'http://127.0.0.1:9090/api/v1/targets?state=active'` → 9 dianas `up`; una consulta PromQL (`count(up == 1)`). |
| 17–18 | **Seguridad P3 re-asegurada** | `bash scripts/verify_p4_seguridad.sh` o recordar la evidencia `docs/p4/evidencias/seguridad_p4_20261214.txt`: puertos cerrados (9000/9090/26379/6379/5672/15672/8080), segmentación, bloqueo 423, zero trust, telemetría solo por rutas del contrato. |
| 18–20 | **Cierre y limitaciones** | Ver §3. |

Verificación global en cualquier momento: `bash scripts/verify_p4.sh` (10 secciones) y
`COMPOSE_FILE_P3=docker-compose.p4.yml bash scripts/verify.sh` (los 5 escenarios del P3 sobre el P4).

---

## 2. Mapa requisito del PDF del curso → qué enseñar

| Exigencia | Dónde se ve | Evidencia |
|---|---|---|
| Completitud funcional (RF) | §2.4 del PDF: 7 módulos, tabla Web/CLI | Flujo registro → lobby → sala con bot → partida WSS → ranking; consola `/admin`; CLI (`jokerarena login`, `rooms create`, `leaderboard`) |
| Load Balancer Pattern + pruebas | `lb/nginx.conf` (`least_conn`, `hash $uri consistent` en `/ws`, `max_fails`, `proxy_next_upstream`); §4.2 | `perf/http/run_lb.ps1`, `run_rodilla.ps1`; resultados `perf/http/resultados/20261214-*` |
| Patrón del equipo (rendimiento) | Cache-Aside Redis + colas acotadas con DLX | §4.2.6; `rabbitmqctl list_queues` |
| Replication {Warm Spare} | Réplica Redis (`--replicaof` + AOF) + Sentinel | `scripts/failover_redis.sh`; §4.3.1 |
| Service Discovery | DNS de Docker + `resolve` en gateway y LB; `/ready` | `nslookup` desde el LB; `/ready` 503 con PostgreSQL detenido (`verify_p4.sh` §6) |
| Cluster Pattern | 3 nodos RabbitMQ, `pause_minority`, colas **quorum** | `rabbitmqctl cluster_status`; `list_queues` con `x-queue-type: quorum` |
| Patrón del equipo (confiabilidad) | Circuit breaker + bulkhead + retry en el motor | Bot detenido; `/metrics` del motor; §4.3 |
| Interoperabilidad | `/metrics` en los 9 componentes + Prometheus | API de Prometheus; `prometheus/README.md` |
| Seguridad P3 re-asegurada | Borde TLS, segmentación, bloqueo, zero trust | `scripts/verify_p4_seguridad.sh`; `docs/p4/evidencias/seguridad_p4_20261214.txt` |

---

## 3. Limitaciones conocidas (decirlas antes de que las pregunten)

1. **Un solo nodo de conexión AMQP.** Las colas son *quorum* (replicadas en los 3 nodos y
   sobreviven a la caída de uno), pero los servicios se conectan a `jokerarena-rabbitmq` (nodo 1).
   Si ese nodo cae, los servicios dejan de publicar/consumir hasta que vuelve. Mitigación futura:
   lista de hosts AMQP en `RABBITMQ_URL` o un proxy TCP delante.
2. **Un solo Sentinel (quórum 1).** Suficiente en un host de desarrollo; en producción se usan 3
   Sentinels. La réplica y el failover funcionan (RTO≈6 s, RPO=0).
3. **Solo Redis está replicado.** PostgreSQL, MongoDB y Neo4j siguen en una instancia; el escenario
   de replicación del P4 es sobre el almacén de sesiones/caché (Redis), como dice §4.3.4.
4. **Prometheus con targets estáticos.** Con `--scale` recolecta una réplica por servicio; para
   seguir todas, `dns_sd_configs` (ejemplo en `prometheus/README.md`).
5. **Resultados de rendimiento en un solo equipo.** k6 y los contenedores comparten CPU (i5-13420H);
   las cifras comparan configuraciones entre sí, no son capacidad absoluta. El límite de 100
   conexiones/IP del gateway explica los 503 a partir de 200 VUs.
6. **Certificado local y valores de ejemplo** en `.env.example` (heredado del P3).

---

## 4. Preguntas frecuentes y respuesta corta

- **¿Por qué el healthcheck usa `/ready` y no `/health`?** `/health` es vida del proceso;
  `/ready` devuelve 503 si falta una dependencia crítica (PostgreSQL, Neo4j…) y es lo que usan los
  `HEALTHCHECK` de Docker de identidad, motor, telemetría, ranking y reglas, además de
  `verify_p4.sh` y `failover_redis.sh`. Oponente, monitor y salas usan sonda de vida porque no
  tienen dependencia crítica para atender.
- **¿Qué pasa si enciendo el P4 sobre volúmenes del P3?** RabbitMQ rechaza redeclarar una cola con
  otros argumentos (`PRECONDITION_FAILED`). Por eso `down -v` la primera vez o
  `bash scripts/migrate_queues.sh` (borra las 5 colas para recrearlas como quorum).
- **¿Cómo se logra la afinidad de sala en el balanceador?** `hash $uri consistent` en `/ws/`
  (sin incluir la query del token): todas las conexiones de una sala van a la misma réplica del
  motor, que guarda la partida en memoria.
- **¿El LB reintenta peticiones no idempotentes?** `proxy_next_upstream` solo ante error de
  conexión o 502/503/504 (no tras una respuesta de la aplicación); 2 intentos, 5 s.
- **¿Dónde está el documento en `.md`?** `docs/p4/p4_2b.md` (fuente del PDF, con las vistas en
  `docs/p4/diagramas/` y las gráficas en `docs/p4/evidencias/graficas/`).

---

## 5. Checklist de 60 segundos antes de entrar

- [ ] `docker compose -f docker-compose.p4.yml ps` → 21 contenedores `healthy`.
- [ ] `https://localhost` carga y `https://localhost/health` responde 200.
- [ ] `jokerarena-lb`, `jokerarena-prometheus`, `jokerarena-rabbitmq`, `jokerarena-rabbitmq-2`,
      `jokerarena-rabbitmq-3`, `jokerarena-redis-replica`, `jokerarena-redis-sentinel` arriba.
- [ ] PDF abierto en §3.1 y §4.2; terminal con el repo en `feat/p4-reliability`.
- [ ] Artefacto `p4_2b.pdf` subido a MiCampus por un solo integrante (fecha límite: lunes 14-dic).

