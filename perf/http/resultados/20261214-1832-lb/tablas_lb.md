# Load Balancer · resultados (mediana de las repeticiones)

| Configuración | Réplicas | Réplicas con tráfico (log del LB) | Peticiones exitosas/s | × frente a 1 réplica | p50 (ms) | p95 (ms) | p99 (ms) | Errores | Reparto entre réplicas |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Ranking con caché | 1 | 1 | 1.486,3 | ×1,00 | 51,52 | 138,92 | 277,85 | 0,00 % | 100,0 % |
| Ranking con caché | 2 | 2 | 2.321,1 | ×1,56 | 39,77 | 69,94 | 121,74 | 0,00 % | 51,3 % / 48,7 % |
| Ranking con caché | 3 | 3 | 2.795,2 | ×1,88 | 31,83 | 66,82 | 93,89 | 0,00 % | 33,6 % / 33,3 % / 33,0 % |
| Ranking sin caché | 1 | 1 | 236,5 | ×1,00 | 372,93 | 706,18 | 1.114,91 | 0,00 % | 100,0 % |
| Ranking sin caché | 2 | 2 | 278,7 | ×1,18 | 310,17 | 747,73 | 999,48 | 0,00 % | 51,0 % / 49,0 % |
| Ranking sin caché | 3 | 3 | 218,4 | ×0,92 | 395,70 | 894,52 | 1.254,74 | 0,00 % | 34,2 % / 33,6 % / 32,2 % |

## Failover (3 réplicas, una se detiene en plena carga)

| Configuración | Peticiones | Exitosas/s | Errores (k6) | Respuestas 5xx del balanceador | p95 (ms) | p99 (ms) | Segundos con errores |
|---|---:|---:|---:|---:|---:|---:|---:|
| Ranking con caché | 90883 | 1.513,7 | 0,000 % | 0 | 136,99 | 251,32 | 0 |
| Ranking sin caché | 16078 | 267,1 | 0,000 % | 0 | 799,43 | 1.141,41 | 0 |
