# 4.1 Seguridad

Responsable de la sección y de la re-verificación: Esteban Andrés Gómez Álvarez · Escenarios del P3:
`docs/p3/secciones/escenario{1..5}_*.md` · Verificación sobre el P4: `scripts/verify_p4.sh`
(sección 9) y `scripts/verify_p4_seguridad.sh` · Evidencias: `docs/p4/evidencias/`.

El enunciado exige que **los escenarios de seguridad del Prototipo 3 se aseguren de nuevo** durante el
rediseño para confiabilidad. Por eso esta sección no añade escenarios nuevos. Revisa cada uno de los
cinco frente a lo que el P4 cambió en la arquitectura y muestra que la medida de respuesta se sigue
cumpliendo.

## 4.1.1 Qué cambia el P4 y qué riesgo trae para cada escenario

| Cambio del P4 | Escenarios afectados | Riesgo que había que descartar |
|---|---|---|
| **Balanceador** (`jokerarena-lb`) entre el gateway y los servicios | 2, 4, 5 | Que el balanceador quede expuesto en el host; que el rate limit del login deje de contar por cliente al agregar un salto; que sea una entrada a los servicios que se salte los controles del gateway. |
| **Réplicas** de los servicios (`--scale`, sin `container_name`) | 4, 5 | Que cada réplica de Identidad firme con una llave distinta; que el contador de fallos, el bloqueo o el cierre de sesión vivan en una sola réplica y el atacante los evite repartiendo intentos. |
| **Contenedores nuevos**: réplica de Redis, Sentinel, 2 nodos de RabbitMQ, Prometheus | 2, 3 | Que publiquen puertos (6379, 26379, 5672, 15672, 9090) o que se conecten a redes que no necesitan y rompan la segmentación. |
| **Failover de Redis** con Sentinel (warm spare) | 4 | Que el bloqueo de una cuenta se pierda al promover la réplica. |
| **`/metrics` y `/ready`** en todos los servicios | 2 | Que los contadores internos (salas, colas, breakers) queden publicados hacia Internet. |
| **Enrutamiento por prefijo en el balanceador** (una sola entrada para todos los servicios) | 4, 5 | Que una ruta comodín del gateway permita llegar a servicios distintos del que el contrato indica. **Este riesgo sí se materializó** (ver 4.1.3). |

## 4.1.2 Escenarios de seguridad re-asegurados

Los cinco escenarios conservan la fuente, el estímulo, el artefacto y la medida del P3. El **entorno**
pasa a ser la topología del P4: 21 contenedores, balanceador, réplicas de los servicios, réplica de
Redis con Sentinel y clúster de RabbitMQ.

### Escenario 1 · Interceptación del tráfico — Secure Channel *(responsable P3: Ángel David Ruiz Barbosa)*

| Parte | Descripción |
|---|---|
| Fuente | Un atacante en la misma red que el jugador (por ejemplo, un wifi público). |
| Estímulo | Captura el tráfico entre el cliente y el sistema para leer contraseñas o tokens JWT y reutilizarlos. |
| Artefacto | Canal entre los clientes (navegador y CLI) y el sistema. |
| Entorno | Operación normal con la topología del P4. |
| Respuesta | Todo el tráfico externo va cifrado con TLS (HTTPS y WSS); el puerto 80 redirige a HTTPS y el navegador recibe HSTS. Los tokens no se escriben en los registros de ningún salto. |
| Medida de la respuesta | 0 credenciales o tokens legibles en el tráfico; el 100 % de las peticiones al puerto 80 recibe 301; el token aparece 0 veces en los logs del reverse proxy, el gateway y el balanceador. |

**Qué cambió en el P4 y cómo se re-asegura.** El P4 no toca el borde: el reverse proxy sigue
terminando TLS y el balanceador está detrás del gateway, dentro de `app-net`. El WebSocket del juego
lleva el token en `?token=`, y ahora atraviesa un salto más. El balanceador registra `$uri`, que no
incluye la query, igual que el reverse proxy y el gateway, así que el token no queda en ningún log.

**Evidencia.** `verify_p4.sh` §9: 80 → `301 https://…` y HSTS presente.
`verify_p4_seguridad.sh` §6: WSS `101` atravesando reverse proxy → gateway → balanceador, y el
token aparece 0 veces en los tres logs.

### Escenario 2 · Ataque directo a componentes internos — Reverse Proxy *(responsable: Esteban Andrés Gómez Álvarez)*

| Parte | Descripción |
|---|---|
| Fuente | Un atacante externo. |
| Estímulo | Escanea los puertos del servidor e intenta conectarse al gateway, al balanceador, a Prometheus, a Sentinel, a RabbitMQ o a las bases de datos, o leer métricas internas. |
| Artefacto | Superficie expuesta del sistema (borde). |
| Entorno | Operación normal con la topología del P4. |
| Respuesta | Solo el reverse proxy es alcanzable. No revela la versión y no publica `/metrics` ni `/ready` de los servicios. |
| Medida de la respuesta | Desde fuera solo responden 80 y 443; los puertos de los contenedores nuevos (9000, 9090, 26379, 5672, 15672) están cerrados; ninguna cabecera revela la versión; `/metrics` no es alcanzable desde fuera. |

**Qué cambió en el P4 y cómo se re-asegura.** Ninguno de los seis contenedores nuevos declara `ports:`.
El balanceador, Prometheus, Sentinel y los nodos 2 y 3 de RabbitMQ solo se alcanzan desde sus redes
internas. `/metrics` y `/ready` existen en cada servicio para Prometheus y para el balanceador, pero el
gateway no tiene ninguna ruta hacia ellos. Hubo que cerrar una ruta comodín que sí permitía llegar al
`/metrics` del balanceador (ver 4.1.3).

**Evidencia.** `verify_p4.sh` §9: solo `jokerarena-reverse-proxy` publica puertos, `8080` cerrado y
`Server` sin versión. `verify_p4_seguridad.sh` §1: puertos 9000, 9090, 26379, 6379, 5672, 15672 y 8080
cerrados en el host, y `https://localhost/metrics` sin métricas internas.

### Escenario 3 · Movimiento lateral desde un contenedor comprometido — Network Segmentation *(responsable P3: Juan David Suárez Coronado)*

| Parte | Descripción |
|---|---|
| Fuente | Un atacante que ejecuta código dentro de un contenedor poco crítico (el Servicio de Oponente, el balanceador o Prometheus). |
| Estímulo | Intenta conectarse desde ese contenedor a las bases de datos, a Redis o al broker. |
| Artefacto | Redes internas de contenedores. |
| Entorno | Operación normal con la topología del P4. |
| Respuesta | La conexión no es posible porque el contenedor no pertenece a esas redes; el resto del sistema sigue funcionando. |
| Medida de la respuesta | El 100 % de las conexiones no permitidas por la tabla de redes falla; el P4 no agrega redes nuevas y las seis internas siguen con `internal: true`. |

**Qué cambió en el P4 y cómo se re-asegura.** Cada contenedor nuevo se conectó **solo** a la red que
necesita, sin crear redes nuevas:

| Contenedor nuevo | edge | app | broker | pg | redis | mongo | neo4j | Por qué |
|---|:---:|:---:|:---:|:---:|:---:|:---:|:---:|---|
| Balanceador (`jokerarena-lb`) | | X | | | | | | Recibe del gateway y reparte a los servicios, que están en `app-net`. |
| Prometheus | | X | | | | | | Recolecta `/metrics` de los servicios y del balanceador. |
| Réplica de Redis | | | | | X | | | Se replica desde el primario. |
| Sentinel | | | | | X | | | Vigila el primario y la réplica. |
| RabbitMQ nodos 2 y 3 | | | X | | | | | Forman el clúster con el nodo 1. |

El balanceador y Prometheus son los contenedores nuevos más expuestos, porque reciben tráfico de la
red de aplicación. Aun así, igual que el Servicio de Oponente en el P3, no pueden resolver ninguna base
de datos.

**Evidencia.** `verify_p4_seguridad.sh` §2:
- Redes de cada contenedor nuevo, que coinciden con la tabla.
- Control positivo: cada contenedor resuelve su destino legítimo.
- Controles negativos:
  - el balanceador no llega a PostgreSQL, Redis, RabbitMQ ni MongoDB;
  - Prometheus no llega a PostgreSQL, Redis ni Neo4j;
  - Sentinel no llega a PostgreSQL, al gateway ni a RabbitMQ;
  - el Oponente no llega a PostgreSQL ni a la réplica de Redis.
- Las 6 redes internas siguen con `internal: true` y el sistema sigue usando solo las 7 redes del P3.

### Escenario 4 · Fuerza bruta contra una cuenta — Account Lockout + Rate Limiting *(patrón del equipo; responsable P3: Jose Arturo Herrera Rivera)*

| Parte | Descripción |
|---|---|
| Fuente | Un atacante que no conoce la contraseña de una cuenta. |
| Estímulo | Un programa prueba muchas contraseñas seguidas contra la misma cuenta, ahora con el Servicio de Identidad **replicado** detrás del balanceador. |
| Artefacto | Servicio de Identidad (N réplicas), API Gateway y Redis (primario + warm spare). |
| Entorno | Operación normal con 2 réplicas de Identidad. |
| Respuesta | El quinto fallo bloquea la cuenta, aunque los intentos caigan en réplicas distintas, y el bloqueo sobrevive a un failover de Redis. El gateway limita las ráfagas por IP del cliente aunque haya un salto más. |
| Medida de la respuesta | Como máximo 5 intentos fallidos por cuenta: el quinto y los siguientes reciben `423`, también con la contraseña correcta. El bloqueo está en el primario y en la réplica de Redis. Las ráfagas de más de 10 peticiones/s por IP reciben `503`. Las 2 réplicas aceptan el mismo token y respetan el mismo cierre de sesión. |

**Qué cambió en el P4 y cómo se re-asegura.**

- **Estado compartido, no local.** El contador (`auth:fail:<usuario>`), el bloqueo
  (`auth:lock:<usuario>`) y la revocación de sesiones (`auth:revoked:<jti>`) viven en Redis, no en
  la memoria de cada réplica. Repartir los intentos entre réplicas no evita el bloqueo.
- **Una sola llave de firma.** Todas las réplicas montan el mismo volumen `p2-authkeys`
  (`JWT_KEY_FILE`), así que firman con la misma llave RSA y publican el mismo JWKS (mismo `kid`). El
  motor y Reglas siguen validando tokens sin importar qué réplica los emitió.
- **El bloqueo sobrevive al failover.** Los clientes de Redis descubren el primario por Sentinel
  (`REDIS_SENTINELS`), y la réplica recibe `auth:lock:*` en streaming. Si el primario cae, la réplica
  promovida ya tiene el bloqueo.
- **El rate limit sigue contando por cliente.** El límite (`limit_req`, 10 r/s y ráfaga de 20) vive
  en el gateway, que recupera la IP real con `real_ip_header X-Forwarded-For` desde el reverse proxy.
  El balanceador está **después** del gateway, así que no cambia lo que el gateway ve. El
  `limit_conn 500` del balanceador funciona como tope global de conexiones del gateway y no como
  control por cliente (ver 4.1.7).

**Evidencia.** `verify_p4_seguridad.sh` §3 y §4:
- Ráfaga de 60 logins en paralelo: una parte recibe `503` del gateway, que cuenta por la IP del
  cliente y no por la del reverse proxy.
- Con 2 réplicas healthy:
  - mismo `kid` en ambas;
  - 10/10 validaciones del mismo token con `200`;
  - cierre de sesión `204` y luego 6/6 con `401`;
  - el quinto fallo da `423` y la contraseña correcta también, con los intentos repartidos entre 2
    réplicas según el log del balanceador;
  - `auth:lock:<usuario>` presente en el primario y en el warm spare.

### Escenario 5 · Cambio de reglas desde la red interna — Zero Trust *(patrón del equipo; responsable P3: Jaisson Andrés Machado Bautista)*

| Parte | Descripción |
|---|---|
| Fuente | Un atacante dentro de la red interna (desde otro contenedor comprometido). |
| Estímulo | Llama al Servicio de Reglas para cambiar el balance del juego sin pasar por el API Gateway: directamente o **a través del balanceador**, que es una entrada nueva en `app-net`. |
| Artefacto | Servicio de Reglas (LiveOps). |
| Entorno | Operación normal con la topología del P4. |
| Respuesta | El servicio valida por sí mismo la firma, el vencimiento, la revocación y el rol `admin` (JWKS de Identidad) antes de aceptar un cambio, sin importar por dónde llegue la petición. |
| Medida de la respuesta | El 100 % de los cambios sin token `admin` válido recibe `401` o `403`, tanto directo como por el balanceador; no se crea ninguna versión nueva del ruleset. |

**Qué cambió en el P4 y cómo se re-asegura.** El balanceador enruta `/liveops/*` sin autenticación
propia: cualquier contenedor de `app-net` podría usarlo para saltarse el `auth_request` del gateway.
Justo para eso está la autorización en el servicio del P3. Como Reglas valida el token por su cuenta,
el camino por el balanceador recibe el mismo `401`/`403` que la llamada directa. Con varias réplicas
de Reglas la validación no cambia, porque todas leen el mismo JWKS y la misma revocación en Redis.

**Evidencia.** `verify_p4.sh` §9: `/admin/liveops/ruleset` sin token → `401`.
`verify_p4_seguridad.sh` §5:
- PUT directo sin token → `401`.
- PUT por `jokerarena-lb:9000` sin token → `401`.
- PUT por el balanceador con token de jugador → `403`.
- La versión del ruleset no cambia.

## 4.1.3 Hallazgo de la re-verificación y corrección

Al revisar las rutas del gateway contra las del balanceador apareció una **regresión de control de
acceso introducida por el P4**:

- **P3:** `location ~ ^/api/telemetry/(.*)$` enviaba `$1` **solo** al Servicio de Telemetría.
- **P4 (antes de corregir):** la misma regla envía `$1` al **balanceador**, que enruta por prefijo
  a todos los servicios. Un jugador con cualquier sesión válida podía:
  - leer `/api/telemetry/admin/cluster/snapshot`, el monitor de administración. El rol `admin` lo
    exige el gateway en `/admin/cluster/*` y el servicio no lo revisa por su cuenta;
  - hacer login por `/api/telemetry/auth/login` **sin el rate limit** del escenario 4;
  - llegar al Servicio de Oponente (`/api/telemetry/bot/*`), que el contrato declara no público, y al
    `/metrics` del balanceador.

**Corrección** (`gateway/nginx.conf`): la regla solo acepta las rutas del contrato de Telemetría.

```nginx
location ~ ^/api/telemetry/((hands|matches|stats)(/.*)?)$ {
    auth_request /_auth;
    proxy_pass http://lb_up/$1$is_args$args;
}
```

Las rutas del contrato (`/hands`, `/matches`, `/matches/{id}`, `/stats`) siguen funcionando; cualquier
otra cae en el `404` del gateway. `verify_p4_seguridad.sh` §1 lo comprueba en las dos direcciones:
`/api/telemetry/matches` → `200`; `admin/cluster/snapshot`, `auth/me`, `metrics` y `bot/decide` bajo
`/api/telemetry/` → `404`.

**Lección para el diseño.** Con un balanceador que concentra a todos los servicios, el gateway debe
enumerar las rutas permitidas en vez de usar comodines, porque el aislamiento por servicio que antes
daba cada `upstream` ya no existe en el siguiente salto.

## 4.1.4 Tácticas arquitectónicas aplicadas

| Categoría | Táctica | Escenario | Qué añade o confirma el P4 |
|---|---|---|---|
| Resistir ataques | Cifrar los datos en tránsito | 1 | El canal TLS termina en el borde; los saltos nuevos son internos y no registran tokens. |
| Resistir ataques | Limitar la exposición (una sola entrada) | 2 | Ninguno de los 6 contenedores nuevos publica puertos; `/metrics` y `/ready` no se enrutan hacia fuera. |
| Resistir ataques | Limitar el acceso (segmentación de red) | 3 | Cada contenedor nuevo solo está en la red que necesita; las mismas 7 redes del P3. |
| Resistir ataques | Autenticar actores | 4, 5 | Una sola llave de firma compartida por todas las réplicas de Identidad. |
| Resistir ataques | Autorizar actores | 5 | Autorización en el servicio, válida también por el balanceador; el gateway enumera rutas en vez de usar comodines. |
| Detectar ataques | Detectar denegación de servicio | 2, 4 | `limit_req` por IP real en el gateway; `limit_conn` en el gateway y en el balanceador. |
| Reaccionar a ataques | Bloquear la cuenta | 4 | Bloqueo en estado compartido (Redis), replicado al warm spare. |
| Reaccionar a ataques | Revocar acceso | 4 | La revocación por `jti` en Redis la respetan todas las réplicas. |
| Recuperarse de ataques | Mantener una pista de auditoría | 5 | Sin cambios: versiones del ruleset con autor y registro de rechazos. |

## 4.1.5 Patrones arquitectónicos aplicados

| Patrón | Escenario | Dónde se ve en las vistas del P4 |
|---|---|---|
| Secure Channel | 1 | C&C: conector HTTPS/WSS cliente → reverse proxy · Despliegue: certificados montados en el reverse proxy |
| Reverse Proxy | 2 | C&C y Capas: único componente de borde · Despliegue: único contenedor con puertos publicados |
| Network Segmentation | 3 | Despliegue: 7 redes; balanceador y Prometheus en `app-net`, Sentinel y réplica en `redis-net`, nodos de RabbitMQ en `broker-net` |
| Account Lockout + Rate Limiting (equipo) | 4 | Capas: seguridad del gateway + lógica de Identidad · Despliegue: estado en Redis (primario + warm spare) |
| Zero Trust / autorización en el servicio (equipo) | 5 | C&C: Reglas → Identidad (JWKS); el balanceador no es frontera de confianza |
| Shared external state (servicios sin estado detrás del balanceador) | 4, 5 | C&C: réplicas de Identidad → Redis; lo que permite escalar sin debilitar el bloqueo |

## 4.1.6 Verificación integrada

```bash
# 1. Sistema P4 arriba y verificación general (incluye la sección 9 de seguridad)
bash scripts/verify_p4.sh --up

# 2. Re-verificación de los cinco escenarios sobre la topología P4
bash scripts/verify_p4_seguridad.sh | tee docs/p4/evidencias/seguridad_p4_20261214.txt
```

`verify_p4.sh` §9 ya está registrado en verde en `docs/p4/evidencias/verify_p4_20261214.txt`:
80 → 301, gateway no expuesto, solo el reverse proxy publica puertos, HSTS, `Server` sin versión y
LiveOps `401` sin token.

> **Pendiente antes de exportar:** correr `verify_p4_seguridad.sh` con el gateway corregido
> (`docker compose -f docker-compose.p4.yml up -d --build jokerarena-gateway`), guardar la salida en
> `docs/p4/evidencias/seguridad_p4_20261214.txt` y pegar aquí el resumen.

```text
(pegar aquí el resumen de verify_p4_seguridad.sh)
```

## 4.1.7 Limitaciones conocidas

Siguen vigentes las del P3: `.env.example` con contraseñas de ejemplo y `AUTH_LOCKOUT_MINUTES=1`,
tráfico interno sin TLS, CA local, límite por IP compartido detrás de una misma red y política
*fail-open* con Redis caído. El P4 agrega estas:

- **Ventana *fail-open* durante el failover de Redis.** Entre la caída del primario y la promoción
  de la réplica (`down-after-milliseconds 5000` más la elección), Identidad no puede leer ni escribir
  contadores. Por la política *fail-open* del P3, el login sigue funcionando **sin contar fallos**
  durante esos segundos (el RTO medido está en la §4.3). Los bloqueos ya creados no se pierden,
  porque están replicados.
- **El balanceador no autentica.** Cualquier contenedor de `app-net` puede llamar a los servicios por
  el balanceador, igual que en el P3 podía llamarlos directamente. Reglas y el Motor verifican la
  firma del token con el JWKS y no se ven afectados. Salas solo lee la identidad del token sin
  verificar la firma, y el Monitor del Clúster confía en el rol que exige el gateway: desde dentro de
  `app-net` siguen tan expuestos como en el P3 (el escenario 3 es lo que impide llegar a `app-net`).
- **`limit_conn` del balanceador mide la IP del gateway.** El balanceador no recupera la IP real
  (no tiene `real_ip_header`), así que su `limit_conn 500` es en la práctica un tope global de
  conexiones por instancia de gateway. El control por cliente vive solo en el gateway
  (`limit_req` del login, `limit_conn 100` general y `4` por cliente en `/ws`).
- **Secretos por defecto en el clúster.** `RABBITMQ_ERLANG_COOKIE` tiene un valor por defecto
  (`jokerarena-p4-cookie`) en el compose y en `.env.example`. Quien conozca la cookie y alcance
  `broker-net` puede unirse al clúster. En un despliegue real se define en `.env` y no se versiona.
- **Redis y Sentinel sin contraseña.** Igual que en el P3, la protección de Redis es la segmentación:
  `redis-net` es interna y solo la usan Identidad, Reglas, Ranking, el Monitor, la réplica y
  Sentinel.
- **Prometheus sin autenticación dentro de `app-net`.** Expone su API solo en la red interna y no
  publica puertos.
