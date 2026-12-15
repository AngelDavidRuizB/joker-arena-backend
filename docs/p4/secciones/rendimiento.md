# 4.2 Rendimiento y escalabilidad

Responsable de la sección y de las pruebas: José Alejandro Solano Garcés · Implementación del
balanceador: rama `feat/p4-reliability` (`lb/`). Scripts: `perf/http/run_lb.ps1` y
`perf/http/resumir_lb.py`. Resultados crudos: `perf/http/resultados/20261214-1832-lb/`.

## 4.2.1 Escenarios de rendimiento y escalabilidad

### Escenario 1 · Picos de jugadores consultando el ranking — **Load Balancer**

| Parte | Descripción |
|---|---|
| **Fuente** | Muchos jugadores (100 usuarios virtuales simultáneos, sin pausa entre peticiones). |
| **Estímulo** | Consultan el ranking global (`GET /api/leaderboard/top`) al mismo tiempo, y en plena carga una instancia del Servicio de Ranking se cae. |
| **Artefacto** | Servicio de Ranking replicado detrás del balanceador (`jokerarena-lb`). |
| **Entorno** | Operación con carga alta, con todo el sistema del P4 y la seguridad del P3 activos (entrada por `https://localhost`). |
| **Respuesta** | El balanceador reparte las peticiones entre las réplicas (`least_conn`); al agregar réplicas, la capacidad aumenta. Si una réplica se cae, la saca del reparto y reintenta en otra (`max_fails`, `proxy_next_upstream`). |
| **Medida de la respuesta** | La capacidad (peticiones exitosas por segundo) crece al pasar de 1 a 2 y 3 réplicas; el reparto entre réplicas queda equilibrado (diferencia menor al 10 %); con una réplica caída en plena carga los errores se mantienen por debajo del 1 %. |

### Escenario 2 · Consultas repetidas y ráfagas de eventos — **Cache-Aside + Queue-Based Load Leveling** (patrón del equipo)

| Parte | Descripción |
|---|---|
| **Fuente** | Jugadores que consultan el mismo ranking muchas veces, y el Motor de Juego que publica eventos de partidas en ráfagas. |
| **Estímulo** | Cientos de lecturas por segundo del mismo resultado (top del ranking) y picos de eventos que llegan más rápido de lo que los consumidores procesan. |
| **Artefacto** | Servicio de Ranking (caché en Redis) y las colas de Telemetría, Ranking y Salas en RabbitMQ. |
| **Entorno** | Operación con carga alta. |
| **Respuesta** | El ranking se sirve desde la caché (Redis, TTL de 30 s) y solo consulta Neo4j cuando la caché vence. Los eventos se encolan en colas **acotadas** (`x-max-length`, `x-max-length-bytes`) y los consumidores los procesan a su ritmo; lo que excede la cota o el contrato va a un *dead-letter exchange* en lugar de crecer sin límite. |
| **Medida de la respuesta** | Con caché el ranking atiende al menos 4 veces más peticiones por segundo que sin ella, con un p95 menor; ninguna cola puede crecer sin límite (todas declaran cota y DLX). |

## 4.2.2 Tácticas aplicadas

| Categoría | Táctica | Dónde | Escenario |
|---|---|---|---|
| Gestionar recursos | **Mantener múltiples copias del cómputo** | Réplicas del Servicio de Ranking (`--scale`) detrás del balanceador | 1 |
| Gestionar recursos | **Programar los recursos (*scheduling policy*)** | `least_conn` en el balanceador: cada petición va a la réplica con menos conexiones activas; afinidad de sala (`hash $uri consistent`) para el Motor | 1 |
| Gestionar recursos | **Mantener múltiples copias de los datos** | Caché del ranking en Redis (cache-aside) | 2 |
| Controlar la demanda | **Limitar el tamaño de las colas / colas acotadas** | `x-max-length` y DLX en las colas de eventos; límites de salas, conexiones y colas internas del Motor | 2 |
| Controlar la demanda | **Limitar la tasa de eventos** | `limit_conn` en el balanceador y `limit_req` en el gateway (login) | 1, 2 |
| Gestionar recursos | **Reutilizar conexiones** | `keepalive` del reverse proxy al gateway, del gateway al balanceador y del balanceador a las réplicas | 1 |
| Detectar fallas (apoyo) | **Detección pasiva de fallos** | `max_fails=2 fail_timeout=10s` y `proxy_next_upstream` (reintento en otra réplica) | 1 |

## 4.2.3 Patrones aplicados

| Patrón | Dónde | Escenario |
|---|---|---|
| **Load Balancer** | `lb/` (nginx): un `upstream` por servicio con `least_conn`, `resolve` y failover; el gateway envía todo al balanceador | 1 |
| **Horizontal Scaling (servicios sin estado)** | Servicio de Ranking con 1, 2 y 3 réplicas; los servicios no tienen `container_name`, así que se escalan con `--scale` | 1 |
| **Session Affinity (sticky routing)** | Motor de Juego: `hash $uri consistent`, para que una sala siempre llegue a la misma réplica | 1 |
| **Cache-Aside** | Servicio de Ranking con Redis (TTL de 30 s) | 2 |
| **Queue-Based Load Leveling** | Colas acotadas con DLX en RabbitMQ entre el Motor y sus consumidores | 2 |

## 4.2.4 Pruebas de rendimiento: metodología

- **Herramienta:** k6 v2.4.0, instalado en Windows (`winget install k6`).
- **Camino completo:** k6 → reverse proxy (TLS) → API Gateway → **balanceador** → réplicas del Servicio de Ranking → Redis / Neo4j. Es decir, con los cinco escenarios de seguridad del P3 activos.
- **Carga:** modelo cerrado (`constant-vus`), 100 usuarios virtuales, 30 s por corrida, 3 repeticiones por configuración; se reporta la mediana.
- **Configuraciones:** 1, 2 y 3 réplicas del Servicio de Ranking (`docker compose up --scale jokerarena-leaderboard-stats-ms=N`), con caché y sin caché (override `perf/http/sin-cache/compose.sin-cache.p4.yml`, que deja al servicio sin Redis ni Sentinel).
- **Reparto:** se cuenta en el log del balanceador a qué réplica (`$upstream_addr`) fue cada petición.
- **Failover:** 3 réplicas, 100 usuarios durante 60 s; a los 20 s se detiene una réplica (`docker stop -t 0`, equivalente a un fallo abrupto). Se registran las respuestas por segundo (exitosas y con error).
- **Latencia:** solo de las respuestas exitosas (`http_req_duration{expected_response:true}`).

**Máquina:** Intel Core i5-13420H (8 núcleos, 12 hilos), 23,7 GiB de RAM, Windows 11, Docker Desktop (WSL2, 12 CPU y 11,5 GiB asignados), k6 v2.4.0. k6 y los 21 contenedores del P4 corren en el mismo equipo y compiten por la CPU: las cifras sirven para comparar configuraciones entre sí, no como capacidad absoluta. Sesión del 14 de diciembre de 2026, 18:32–18:50 (20 corridas, unos 18 minutos).

## 4.2.5 Resultados

Sesión `perf/http/resultados/20261214-1832-lb`, mediana de 3 repeticiones de 30 s con 100 usuarios virtuales.

### Capacidad con 1, 2 y 3 réplicas detrás del balanceador

| Configuración | Réplicas | Peticiones exitosas/s | × frente a 1 réplica | p50 (ms) | p95 (ms) | p99 (ms) | Errores | Reparto entre réplicas (log del balanceador) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Ranking **con caché** | 1 | 1.486,3 | ×1,00 | 51,52 | 138,92 | 277,85 | 0 % | 100 % |
| Ranking **con caché** | 2 | 2.321,1 | **×1,56** | 39,77 | 69,94 | 121,74 | 0 % | 51,3 % / 48,7 % |
| Ranking **con caché** | 3 | 2.795,2 | **×1,88** | 31,83 | 66,82 | 93,89 | 0 % | 33,6 % / 33,3 % / 33,0 % |
| Ranking **sin caché** | 1 | 236,5 | ×1,00 | 372,93 | 706,18 | 1.114,91 | 0 % | 100 % |
| Ranking **sin caché** | 2 | 278,7 | ×1,18 | 310,17 | 747,73 | 999,48 | 0 % | 51,0 % / 49,0 % |
| Ranking **sin caché** | 3 | 218,4 | ×0,92 | 395,70 | 894,52 | 1.254,74 | 0 % | 34,2 % / 33,6 % / 32,2 % |

![Capacidad relativa a 1 réplica](../../../perf/http/resultados/20261214-1832-lb/graficas/lb_escalamiento.png)

### Failover: 3 réplicas, una se detiene a los 20 s (60 s de carga)

| Configuración | Peticiones | Exitosas/s | Errores vistos por el cliente | Respuestas 5xx del balanceador | Peticiones reintentadas en otra réplica | p95 (ms) | p99 (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Ranking con caché | 90.883 | 1.513,7 | **0 %** | **0** | 17 | 136,99 | 251,32 |
| Ranking sin caché | 16.078 | 267,1 | **0 %** | **0** | 34 | 799,43 | 1.141,41 |

![Failover con caché](../../../perf/http/resultados/20261214-1832-lb/graficas/lb_failover_cache.png)

La línea de tiempo por segundo de las dos corridas está en `lb-failover-cache-n3.timeline.csv` y
`lb-failover-sin-cache-n3.timeline.csv`, y la gráfica del modo sin caché en
`graficas/lb_failover_sin_cache.png`.

### Rodilla de la curva de carga

Sesión `perf/http/resultados/20261214-1904-rodilla` (19:04–19:22, 28 corridas): barrido de usuarios
sobre el mismo ranking, con 1 y 3 réplicas detrás del balanceador, mediana de 2 corridas de 30 s.
La **rodilla** es el nivel desde el cual más usuarios ya no dan más capacidad (sube menos de un
10 %) y solo aumentan la latencia.

| Ranking | 10 usuarios | 50 usuarios | 100 usuarios | Rodilla |
|---|---:|---:|---:|---|
| **Con caché · 1 réplica** | 1.755 /s · p95 9 ms | **2.074 /s** · p95 34 ms | 2.073 /s · p95 66 ms | **50 usuarios** |
| **Con caché · 3 réplicas** | 1.254 /s · p95 17 ms | 2.361 /s · p95 39 ms | **2.758 /s** · p95 68 ms | **100 usuarios** |
| **Sin caché · 1 réplica** | **309 /s** · p95 51 ms | 296 /s (50) · p95 306 ms | 262 /s · p95 635 ms | **10–25 usuarios** |

Todas estas corridas tuvieron 0 % de errores. Sin caché se probó además con 25 usuarios (323 /s,
p95 126 ms).

![Rodilla del ranking con caché](../../../perf/http/resultados/20261214-1904-rodilla/graficas/rodilla_cache_rps.png)

La latencia p95 está en `graficas/rodilla_cache_p95.png` y la curva sin caché en
`graficas/rodilla_sin_cache_rps.png`. Las tablas completas, en `tablas_rodilla.md`.

**Por encima de 100 usuarios: el límite de conexiones del gateway.** Con 200 y 400 usuarios el gateway
rechaza con `503` el 85–88 % de las peticiones con 1 réplica y el 42–66 % con 3. No es una falla:
`gateway/nginx.conf` (P4) limita a **100 conexiones simultáneas por IP** (`limit_conn conn_per_ip 100`),
y k6 envía todos los usuarios virtuales desde una sola IP (el equipo de pruebas), así que por encima
de 100 las conexiones de más se rechazan de inmediato. Con jugadores reales, cada uno con su IP, ese
límite no se alcanzaría. Es la táctica **limitar la demanda** en acción: el sistema rechaza el exceso
en el borde en lugar de degradarse para todos. Con 3 réplicas se rechaza menos porque cada petición
termina antes y hay menos conexiones abiertas a la vez.

## 4.2.6 Análisis

**1. El balanceador reparte de forma equilibrada.** Con 2 réplicas el reparto es 51/49 % y con 3
es 34/33/33 %: la diferencia entre réplicas es menor al 3 % (la medida pedía menos del 10 %).
`least_conn` envía cada petición a la réplica con menos conexiones abiertas, y el DNS de Docker
(`resolve`) le da al balanceador las direcciones de todas las réplicas sin configurarlas a mano.

**2. Con caché, más réplicas dan más capacidad (escenario 1 cumplido).** De 1 a 2 réplicas la
capacidad sube **×1,56** y con 3 llega a **×1,88** (de 1.486 a 2.795 peticiones/s), mientras el p95
baja a la mitad (de 139 a 67 ms) y el p99 a un tercio, sin errores. El crecimiento no es lineal
(el ideal sería ×3) porque todas las réplicas comparten la misma CPU del portátil con k6, el reverse
proxy, el gateway, el balanceador y los otros 17 contenedores: a partir de cierto punto el límite es
la máquina, no el servicio.

**3. Sin caché, agregar réplicas no sirve: el cuello de botella es Neo4j.** Con 1, 2 y 3 réplicas
el ranking sin caché se queda en ~220–280 peticiones/s, y con 3 réplicas incluso empeora (×0,92,
p95 de 895 ms). Todas las réplicas consultan la **misma** instancia de Neo4j, que es la que se
satura: más réplicas solo le mandan más consultas a la vez y aumentan la contención. Es la lección
principal de la prueba: **el balanceo horizontal solo funciona si el recurso compartido no es el
cuello de botella.** Por eso el escenario 2 (cache-aside) es lo que hace efectivo al escenario 1: la
caché saca la carga de Neo4j y deja que el servicio, que no tiene estado, escale.

**4. Efecto de la caché (escenario 2 cumplido).** Con caché el ranking atiende **6,3 veces** más
peticiones por segundo con 1 réplica (1.486 frente a 237) y **12,8 veces** más con 3 réplicas
(2.795 frente a 218), con un p95 entre 5 y 13 veces menor.

**5. Failover sin errores.** Al detener una de las 3 réplicas en plena carga, el cliente no vio
**ningún error** (0 de 90.883 peticiones con caché y 0 de 16.078 sin caché) y el balanceador no
respondió ningún 5xx. Las peticiones que estaban en la réplica caída se reintentaron en otra
(`proxy_next_upstream`: 17 con caché y 34 sin caché) y desde ese momento la réplica quedó fuera del
reparto (`max_fails=2 fail_timeout=10s`). La capacidad durante el resto de la prueba es la de 2
réplicas. Las oscilaciones de la gráfica por segundo aparecen antes y después de la caída y se deben
a que k6 y los contenedores comparten el equipo.

**7. La rodilla y cómo la mueve el balanceador.** Con 1 réplica la rodilla del ranking con caché está
en **50 usuarios**: de 50 a 100 la capacidad no cambia (2.074 frente a 2.073 peticiones/s) y el p95 se
duplica (34 → 66 ms). Con **3 réplicas la rodilla se corre a 100 usuarios** y el techo sube un 33 %
(2.758 peticiones/s). Sin caché la rodilla está entre **10 y 25 usuarios** (~310–320 peticiones/s) y
desde ahí solo crece la latencia (p95 de 51 a 635 ms con 100 usuarios): igual que en el P3, el límite
es Neo4j. En resumen: el balanceador con réplicas **desplaza la rodilla** hacia más usuarios, y la caché
**sube el techo** de capacidad unas 7 veces.

**6. Costo del salto extra.** Con 1 réplica, el ranking con caché da 1.486 peticiones/s, frente a
2.244 en el P3 sobre HTTPS con el mismo número de usuarios (`docs/p3/rendimiento/http.md`, sección
7.4). La diferencia viene del salto adicional (gateway → balanceador) y de los 6 contenedores nuevos
del P4 (réplica de Redis, Sentinel, 2 nodos de RabbitMQ, Prometheus y el balanceador), que compiten
por la misma CPU. Con 2 réplicas el P4 ya supera al P3 (2.321 peticiones/s).

## 4.2.7 Comandos exactos

```powershell
# Sesión completa (escalado 1/2/3 réplicas con y sin caché + failover)
powershell -ExecutionPolicy Bypass -File perf/http/run_lb.ps1 -ComposeDir C:\ruta\del\stack
python perf/http/resumir_lb.py perf/http/resultados/<fecha>-lb

# Una corrida a mano (el número de réplicas se fija antes con --scale)
docker compose -f docker-compose.p4.yml up -d --no-deps --wait --scale jokerarena-leaderboard-stats-ms=3 jokerarena-leaderboard-stats-ms
k6 run --summary-export lb.json -e BASE_URL=https://localhost -e VUS=100 -e DURATION=30s -e MODO=cache perf/http/ranking.js

# Rodilla: barrido de usuarios con 1 y 3 réplicas (con caché) y sin caché
powershell -ExecutionPolicy Bypass -File perf/http/run_rodilla.ps1 -ComposeDir C:\ruta\del\stack
python perf/http/resumir_lb.py perf/http/resultados/<fecha>-rodilla
```

El comando exacto de cada corrida y su hora están en `manifiesto.csv` de la sesión.

## 4.2.8 Limitaciones

- **Un solo equipo.** k6 y los 21 contenedores comparten la CPU; en servidores separados el
  escalamiento sería más cercano al lineal. Por eso se comparan configuraciones entre sí.
- **Sesiones distintas.** La comparación con el P3 (punto 6) mezcla sesiones de días diferentes en
  el mismo equipo; sirve como orden de magnitud.
- **Neo4j y PostgreSQL tienen una sola instancia.** Por eso el ranking sin caché no escala; replicar
  la base de datos de grafos queda fuera del alcance del P4.
- **El balanceador es una sola instancia.** Se puede escalar (`--scale jokerarena-lb=2`, el gateway
  lo descubre por DNS), pero las pruebas se hicieron con una.
- **Detección pasiva.** El balanceador saca una réplica cuando falla una petición (`max_fails`), no
  consulta `/ready` de forma activa (nginx OSS no tiene *health checks* activos).
- **Límite por IP en las pruebas.** k6 envía todo desde una sola IP, así que por encima de 100
  usuarios simultáneos se mide el límite de conexiones del gateway (`limit_conn conn_per_ip 100`) y
  no la capacidad del servicio. Para medir más allá habría que generar carga desde varias IP o subir
  ese límite solo durante la prueba.
- **Cola acotada sin prueba de desborde.** La medición del escenario 2 cubre la caché; las colas
  acotadas se verificaron por configuración (`verify_p4.sh`: todas declaran `x-max-length` y DLX),
  no con una prueba de carga que las llene.
