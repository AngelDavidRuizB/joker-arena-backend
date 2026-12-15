# Rodilla de la curva de carga (mediana de las repeticiones)


## Ranking con caché · 1 réplica(s)

| Usuarios | Peticiones exitosas/s | Cambio frente al nivel anterior | p50 (ms) | p95 (ms) | p99 (ms) | Errores |
|---:|---:|---:|---:|---:|---:|---:|
| 10 | 1.755,0 | — | 5,06 | 8,90 | 12,62 | 0,00 % |
| 50 | 2.074,1 | +18,2 % | 22,73 | 34,04 | 44,66 | 0,00 % |
| 100 | 2.072,9 | -0,1 % | 45,47 | 66,40 | 82,26 | 0,00 % |
| 200 | 831,3 | -59,9 % | 130,72 | 226,95 | 339,00 | 85,24 % |
| 400 | 767,5 | -7,7 % | 173,44 | 338,06 | 505,31 | 88,17 % |

**Rodilla:** en 50 usuarios (desde ahí la capacidad crece menos de un 10 %).

## Ranking con caché · 3 réplica(s)

| Usuarios | Peticiones exitosas/s | Cambio frente al nivel anterior | p50 (ms) | p95 (ms) | p99 (ms) | Errores |
|---:|---:|---:|---:|---:|---:|---:|
| 10 | 1.253,8 | — | 6,57 | 16,66 | 26,59 | 0,00 % |
| 50 | 2.361,1 | +88,3 % | 18,73 | 39,15 | 57,27 | 0,00 % |
| 100 | 2.757,8 | +16,8 % | 32,02 | 68,45 | 100,62 | 0,00 % |
| 200 | 2.231,8 | -19,1 % | 66,28 | 144,40 | 202,68 | 41,67 % |
| 400 | 1.644,2 | -26,3 % | 114,36 | 281,99 | 390,68 | 66,11 % |

**Rodilla:** en 100 usuarios (desde ahí la capacidad crece menos de un 10 %).

## Ranking sin caché · 1 réplica(s)

| Usuarios | Peticiones exitosas/s | Cambio frente al nivel anterior | p50 (ms) | p95 (ms) | p99 (ms) | Errores |
|---:|---:|---:|---:|---:|---:|---:|
| 10 | 308,6 | — | 29,82 | 50,86 | 68,36 | 0,00 % |
| 25 | 322,5 | +4,5 % | 71,86 | 125,95 | 174,48 | 0,00 % |
| 50 | 295,6 | -8,3 % | 155,53 | 305,73 | 419,74 | 0,00 % |
| 100 | 261,6 | -11,5 % | 355,27 | 634,61 | 915,41 | 0,00 % |

**Rodilla:** en 10 usuarios (desde ahí la capacidad crece menos de un 10 %).
