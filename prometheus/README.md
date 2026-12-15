# Prometheus — recolección de métricas (Prototipo 4 · interoperabilidad)

`docker-compose.p4.yml` levanta `jokerarena-prometheus` (`prom/prometheus:v2.55.1`) con
`prometheus/prometheus.yml` montado en `/etc/prometheus/prometheus.yml`. Recolecta cada 10 s el
`GET /metrics` de los 8 microservicios y del balanceador (formato de exposición de Prometheus) y
guarda las series en el volumen `p4-prometheus` con retención de 2 h.

- **Solo red interna:** el contenedor está únicamente en `app-net` y no publica puertos en el host
  (lo comprueba `scripts/verify_p4_seguridad.sh`). Se consulta desde dentro:
  `docker exec jokerarena-prometheus wget -qO- 'http://127.0.0.1:9090/api/v1/targets?state=active'`.
- **Sin dependencias del juego:** Prometheus no conoce el dominio; solo lee el formato estándar.
  Cualquier otro consumidor compatible (Grafana, VictoriaMetrics, OpenTelemetry Collector) puede
  leer los mismos `/metrics`.

## Targets estáticos y réplicas (`--scale`)

`prometheus.yml` usa `static_configs` con el nombre DNS de cada servicio. Con
`docker compose up --scale <servicio>=N` ese nombre resuelve a varias direcciones, pero Prometheus
recolecta **solo una** por target. Para seguir todas las réplicas, sustituya el bloque del servicio
por descubrimiento DNS de Docker:

```yaml
  - job_name: jokerarena-ranking-replicas
    metrics_path: /metrics
    dns_sd_configs:
      - names: ["jokerarena-leaderboard-stats-ms"]
        type: A
        port: 8086
        refresh_interval: 10s
```

El resto del formato de las métricas (`# HELP`, `# TYPE`, `nombre{etiquetas} valor`) no cambia.
Ver también `docs/p4/secciones/interoperabilidad.md` y `contracts/http-routes.md`.
