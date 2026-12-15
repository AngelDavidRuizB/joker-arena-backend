# Documentación del Prototipo 4 (Equipo 2b)

| Archivo | Contenido |
|---|---|
| `p4_2b.md` / `p4_2b.pdf` | Artefacto de entrega (34 páginas). El `.md` es la fuente Markdown reconstruida desde el PDF entregable; las imágenes están en `diagramas/`, `logo_jokerarena.jpg` y `evidencias/graficas/`. |
| `diagramas/` | Las cuatro vistas P4: C&C, Despliegue, Capas y Descomposición (`*_view_p4.png`), extraídas del artefacto. |
| `secciones/` | Redacción fuente por atributo: `seguridad.md`, `rendimiento.md`, `interoperabilidad.md` y `decisiones_b2_b4.md`. |
| `evidencias/` | Salidas de `verify_p4.sh` y `verify_p4_seguridad.sh` del 14-dic-2026, y las gráficas de resultados en `evidencias/graficas/`. |
| `guia_sustentacion.md` | Guion de la presentación del 15-dic-2026 (demo por escenario, limitaciones y preguntas frecuentes). |

## Nota de vigencia (posterior al PDF entregable)

El PDF se generó el 14-dic-2026 a partir de la rama `feat/p4-reliability` en `c482c72`. Después de
esa fecha y antes de la sustentación se consolidaron tres cambios que **no** están reflejados en el
texto del PDF (sí en el repositorio):

1. **Colas quorum por defecto en el P4:** `docker-compose.p4.yml` inyecta `QUEUE_TYPE=quorum` a los
   seis servicios del bus. La limitación de §4.3.4 («las colas del sistema son `classic`») queda
   superada en la topología P4; el nodo 1 sigue siendo el único punto de conexión AMQP.
   Cambiar de `classic` a `quorum` exige recrear las colas: `down -v` o `scripts/migrate_queues.sh`.
2. **`/ready` consumido por los healthchecks de Docker** de identidad, motor, telemetría, ranking y
   reglas (`HEALTHCHECK` en cada Dockerfile). Oponente, monitor y salas mantienen sonda de vida.
3. **Material versionado:** vistas PNG, gráficas de resultados, logo, esta guía de sustentación y la
   fuente `.md`. `docs/p4/p4_2b.pdf` quedó exceptuado en `.gitignore` y trackeado en git.

Evidencias históricas: `evidencias/verify_p4_20261214.txt` y `evidencias/seguridad_p4_20261214.txt`
se ejecutaron con las colas `classic` (por eso `verify_p4.sh` muestra el aviso «sin colas quorum»).
Para regenerarlas con la configuración actual: `docker compose -f docker-compose.p4.yml down -v`,
levantar de nuevo y correr `bash scripts/verify_p4.sh` (la sección 7 debe reportar «hay colas quorum»).
