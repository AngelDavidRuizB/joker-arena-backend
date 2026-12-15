# 4.4 Interoperabilidad

Responsable de la sección: José Alejandro Solano Garcés · Implementación: rama `feat/p4-reliability`
(`/metrics` en los servicios y en el balanceador, `prometheus/prometheus.yml`).

## 4.4.1 Escenario de interoperabilidad · Observabilidad con un sistema externo estándar

| Parte | Descripción |
|---|---|
| **Fuente** | Un sistema externo de monitoreo (Prometheus), que no conoce el dominio del juego ni los lenguajes en que están escritos los servicios. |
| **Estímulo** | Cada 10 s pide las métricas de los 8 microservicios y del balanceador para guardarlas como series de tiempo y consultarlas. |
| **Artefacto** | Los 8 servicios (Go, Python, C#, Rust y TypeScript) y el balanceador (nginx). |
| **Entorno** | Operación normal, con el sistema completo del P4 desplegado (21 contenedores). |
| **Respuesta** | Cada componente expone `GET /metrics` en el formato de texto estándar de Prometheus (*exposition format*: `# HELP`, `# TYPE`, `nombre{etiquetas} valor`). Prometheus las recolecta e interpreta sin adaptadores ni código específico de JokerArena. |
| **Medida de la respuesta** | El 100 % de las dianas configuradas aparecen con `up = 1`, y una métrica de negocio (por ejemplo, salas activas del motor) se puede consultar con PromQL desde Prometheus. |

## 4.4.2 Tácticas aplicadas

| Táctica (interoperabilidad) | Cómo se aplica |
|---|---|
| **Adherirse a estándares** | Todas las métricas usan el formato de exposición de Prometheus, un estándar de facto (base de OpenMetrics), sin importar el lenguaje del servicio. |
| **Orquestar / interfaz común** | Un mismo contrato en todos los componentes: `GET /metrics` en el puerto de cada servicio, y `/health` y `/ready` como contrato de estado. |
| **Descubrir (*locate*)** | Prometheus encuentra cada diana por su nombre en el DNS interno de Docker (red `app-net`); no usa direcciones IP fijas. |
| **Adaptar la interfaz** | Cada servicio traduce su estado interno (salas, colas, breakers, conexiones) a contadores y *gauges* con nombre y etiquetas, sin exponer su modelo de datos. |

## 4.4.3 Patrones aplicados

| Patrón | Dónde |
|---|---|
| **Application Metrics / Observability (exposición de métricas)** | `GET /metrics` en los 8 servicios y en el balanceador. |
| **Pull model / Scraper** | Prometheus (`jokerarena-prometheus`) recolecta cada 10 s según `prometheus/prometheus.yml`. |
| **Health Check API** | `/health` (vivo) y `/ready` (listo para recibir tráfico) en los mismos servicios. |

La seguridad del P3 se conserva: Prometheus está solo en `app-net`, no publica puertos y no es
alcanzable desde fuera; solo el reverse proxy publica 80 y 443.

## 4.4.4 Evidencia

Sobre el sistema completo del P4 (21 contenedores), 14 de diciembre de 2026. Consultas hechas a la
API de Prometheus desde su propio contenedor (no publica puertos):

```text
$ docker exec jokerarena-prometheus wget -qO- 'http://127.0.0.1:9090/api/v1/targets?state=active'
jokerarena-game-engine-ms:8081        up    (Go)
jokerarena-auth-identity-ms:8082      up    (Python)
jokerarena-rooms-lobby-ms:8083        up    (C#)
jokerarena-bot-ai-ms:8084             up    (Rust)
jokerarena-telemetry-ms:8085          up    (Python)
jokerarena-leaderboard-stats-ms:8086  up    (TypeScript)
jokerarena-liveops-rules-ms:8087      up    (TypeScript)
jokerarena-cluster-monitor-ms:8088    up    (Go)
jokerarena-lb:9000                    up    (nginx)
total 9 · up 9

# PromQL
count(up == 1)                              => 9
jokerarena_engine_max_rooms                 => 500
jokerarena_engine_circuit_breaker_state{dependency="bot-ai-ms"}        => 0  (cerrado)
jokerarena_engine_circuit_breaker_state{dependency="rooms-lobby-ms"}   => 0
jokerarena_engine_circuit_breaker_state{dependency="liveops-rules-ms"} => 0
jokerarena_auth_redis_up                    => 1
```

Formato que expone cada servicio (ejemplo del Motor de Juego, `GET /metrics`):

```text
# HELP jokerarena_engine_active_rooms Salas con sesión activa en memoria.
# TYPE jokerarena_engine_active_rooms gauge
jokerarena_engine_active_rooms 0
# HELP jokerarena_engine_circuit_breaker_state Estado del breaker (0 cerrado, 1 medio abierto, 2 abierto).
# TYPE jokerarena_engine_circuit_breaker_state gauge
jokerarena_engine_circuit_breaker_state{dependency="bot-ai-ms"} 0
```

En total Prometheus recolecta 49 series propias (`jokerarena_*`): salas y conexiones del motor,
estado de los *circuit breakers* y *bulkheads*, eventos procesados y rechazados por cola, estado de
Redis/PostgreSQL/RabbitMQ en cada servicio y decisiones del bot. `scripts/verify_p4.sh` (sección 10)
lo comprueba automáticamente: «Prometheus responde y tiene series de `up`», «todas las dianas de
`/metrics` están arriba» y «Prometheus ve las métricas del motor».

## 4.4.5 Resultado

**Se cumple la medida.** Las 9 dianas (8 servicios en 5 lenguajes y el balanceador) están en `up = 1`
y sus métricas se consultan con PromQL sin ningún adaptador: Prometheus no sabe nada del juego, solo
del formato estándar. El mismo contrato sirve para cualquier otra herramienta compatible con ese
formato (Grafana, Datadog, VictoriaMetrics, OpenTelemetry Collector).

## 4.4.6 Limitaciones

- Prometheus usa `static_configs` con el nombre de cada servicio. Cuando un servicio corre con
  varias réplicas (`--scale`), el nombre resuelve a varias direcciones y Prometheus recolecta solo
  una de ellas. Las cifras de rendimiento por réplica se midieron con k6 y el log del balanceador,
  no con Prometheus. Para seguir a todas las réplicas se puede usar `dns_sd_configs` (tipo `A`).
- No hay panel (Grafana) ni alertas configuradas en Prometheus; las consultas se hacen por su API.
