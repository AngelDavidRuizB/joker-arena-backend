# Decisiones de diseño · B2 (`/ready`) y B4 (balanceador único)

Responsable: Esteban Andrés Gómez Álvarez · Hallazgos B2 y B4 de `P4_CHECKLIST_2b_v2.md` §4 ·
Este texto va en la §4.3 (Confiabilidad), junto al escenario de Service Discovery y en las
limitaciones.

Ninguna de las dos decisiones cambia código. Las dos dejan por escrito una elección consciente que el
equipo debe poder defender en la sustentación.

## B2 · Descubrimiento con detección pasiva y `/ready` como sonda

**Situación.** Los 8 servicios y el balanceador exponen `/ready`, que responde `503` cuando falta una
dependencia crítica (verificado: el motor pasa a `503` sin PostgreSQL y vuelve a `200` al
recuperarla, `verify_p4.sh` §6). Sin embargo, los healthchecks de Docker usan `/health` y el
balanceador no consulta `/ready`.

**Decisión.** El descubrimiento de servicios del P4 es **DNS de Docker + detección pasiva en el
balanceador**. `/ready` queda como sonda de *readiness* para operación y para Prometheus, no como
filtro de enrutamiento.

**Por qué no se conectó `/ready` al enrutamiento:**

1. **nginx de código abierto no hace chequeos activos.** La directiva `health_check` es de nginx Plus.
   El balanceador solo puede detectar fallos con las propias peticiones (`max_fails`,
   `proxy_next_upstream`).
2. **Cambiar el healthcheck de Docker a `/ready` no saca a la instancia del reparto.** El DNS embebido
   de Docker Compose devuelve todos los contenedores en ejecución, healthy o no. El único efecto sería
   marcar *unhealthy* y bloquear los `depends_on: service_healthy` del arranque, sin cambiar a quién
   llega el tráfico.
3. **Mezclar *liveness* y *readiness* es contraproducente.** `/health` responde «el proceso está
   vivo» y `/ready` responde «puedo atender ahora». Si el healthcheck usara `/ready`, la caída de
   PostgreSQL marcaría *unhealthy* a todos los servicios a la vez, aunque el problema sea de la base
   de datos.

**Cómo reacciona hoy el sistema a una instancia no lista.** Si la instancia no acepta la conexión,
expira o responde `502`/`503`/`504`, `proxy_next_upstream` reintenta la petición en otra réplica
(2 intentos, 5 s), y `max_fails=2 fail_timeout=10s` saca a esa instancia del reparto durante 10 s. Es
el comportamiento medido en el failover de §4.2: 0 errores y 0 respuestas 5xx al detener una de 3
réplicas en plena carga.

**Qué se diría en una versión de producción.** Usar un orquestador que sí filtre por *readiness*
(Kubernetes `readinessProbe` sobre `/ready`, o Consul con health checks) o un balanceador con chequeos
activos (HAProxy, Envoy, nginx Plus). El contrato `/ready` ya está listo para eso en los 8 servicios.

## B4 · El balanceador como punto único de fallo

**Situación.** Hay un solo contenedor `jokerarena-lb`. Si cae, el gateway no tiene a quién enviar y
el sistema responde `503`, aunque los servicios estén sanos.

**Decisión.** Se acepta como **límite conocido del prototipo** y se documenta cómo eliminarlo sin
cambiar código.

**Mitigaciones que ya existen:**

- El balanceador **no guarda estado** (la afinidad de sala es un hash de la URI), así que reiniciarlo
  no pierde nada. Tiene `restart: unless-stopped` y vuelve en segundos.
- **No tiene `container_name`**, así que se puede escalar: `docker compose -f docker-compose.p4.yml up
  -d --scale jokerarena-lb=2`. El gateway lo descubre por DNS (`server jokerarena-lb:9000 resolve`) y
  `proxy_next_upstream error timeout http_502 http_503 http_504` con `proxy_next_upstream_tries 2`
  reintenta en la otra réplica si una falla. Con 2 réplicas, el hash consistente de `/ws` da la misma
  réplica del motor en ambas instancias del balanceador, porque las dos ven las mismas réplicas.
- **No se añadió `max_fails` en `lb_up` del gateway.** nginx ignora `max_fails` y `fail_timeout`
  cuando el grupo tiene un único servidor, que es el caso por defecto. Con 2 réplicas el reintento
  de `proxy_next_upstream` ya cubre el fallo.

**Lo que no se resuelve en un solo host.** El reverse proxy y el gateway también son instancias
únicas, y todo corre en una sola máquina con Docker Desktop. La alta disponibilidad real del borde
exigiría varios hosts y una IP virtual (keepalived/VRRP) o un balanceador del proveedor de nube.
Queda fuera del alcance del prototipo.

**Demostración opcional (si sobra tiempo para la sustentación):**

```bash
docker compose -f docker-compose.p4.yml up -d --scale jokerarena-lb=2 jokerarena-lb
docker kill $(docker compose -f docker-compose.p4.yml ps -q jokerarena-lb | tail -1)
for i in $(seq 1 20); do curl -s --cacert edge/certs/jokerarena-ca.crt -o /dev/null -w '%{http_code}\n' \
  https://localhost/api/leaderboard/top; done | sort | uniq -c      # esperado: 20 × 200
docker compose -f docker-compose.p4.yml up -d --scale jokerarena-lb=1 jokerarena-lb
```
