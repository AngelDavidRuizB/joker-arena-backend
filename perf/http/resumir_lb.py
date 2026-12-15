#!/usr/bin/env python3
# =============================================================================
# JokerArena P4 · Escenario de rendimiento 1 (Load Balancer) · resumen de k6
# Responsable: José Alejandro Solano Garcés
#
#   python perf/http/resumir_lb.py perf/http/resultados/<fecha>-lb
#
# Genera en esa carpeta:
#   resumen_lb.csv     una fila por corrida
#   tablas_lb.md       capacidad por número de réplicas (mediana) y failover
#   graficas/*.png     escalamiento relativo y línea de tiempo del failover
# =============================================================================
import csv
import gzip
import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from resumir import FONDO, GRID, SERIE, TXT1, TXT2, num  # noqa: E402

NOMBRE = re.compile(r"^lb-ranking-(?P<modo>cache|sin-cache)-n(?P<n>\d+)-r(?P<rep>\d+)\.json$")
ETQ = {"cache": "Ranking con caché", "sin-cache": "Ranking sin caché"}


def leer_manifiesto(carpeta: Path):
    f = carpeta / "manifiesto.csv"
    if not f.exists():
        return {}
    with open(f, encoding="utf-8-sig") as fh:
        return {r["archivo"]: r for r in csv.DictReader(fh)}


def metricas(f: Path):
    met = json.loads(f.read_text(encoding="utf-8-sig"))["metrics"]
    dur = met.get("http_req_duration{expected_response:true}") or met.get("http_req_duration", {})
    reqs = met.get("http_reqs", {})
    fall = met.get("http_req_failed", {}).get("value", 0.0)
    return {
        "peticiones": int(reqs.get("count", 0)),
        "rps": round(reqs.get("rate", 0.0), 1),
        "rps_ok": round(reqs.get("rate", 0.0) * (1 - fall), 1),
        "p50_ms": round(dur.get("med", 0.0), 2),
        "p95_ms": round(dur.get("p(95)", 0.0), 2),
        "p99_ms": round(dur.get("p(99)", 0.0), 2),
        "errores_pct": round(100 * fall, 3),
        "cache_hit_pct": round(100 * met["ranking_cache_hit"]["value"], 1) if "ranking_cache_hit" in met else "",
    }


def reparto_pct(texto: str):
    """'172.x=100;172.y=98' -> '50,5 % / 49,5 %' (porcentaje por réplica)."""
    pares = [p.split("=") for p in texto.split(";") if "=" in p]
    tot = sum(int(v) for _, v in pares)
    if not tot:
        return "—"
    return " / ".join(f"{num(100 * int(v) / tot, 1)} %" for _, v in sorted(pares, key=lambda x: -int(x[1])))


def linea_tiempo(csv_gz: Path):
    """Por segundo: respuestas exitosas, fallidas y p95 de las exitosas."""
    ok, mal, lat = defaultdict(int), defaultdict(int), defaultdict(list)
    t0 = None
    with gzip.open(csv_gz, "rt", encoding="utf-8") as fh:
        for r in csv.DictReader(fh):
            if r["metric_name"] not in ("http_reqs", "http_req_duration") or "setup" in (r.get("group") or ""):
                continue
            if r.get("name", "").startswith("setup"):
                continue
            t = int(float(r["timestamp"]))
            t0 = t if t0 is None else min(t0, t)
            exitosa = r.get("expected_response") == "true"
            if r["metric_name"] == "http_reqs":
                (ok if exitosa else mal)[t] += 1
            elif exitosa:
                lat[t].append(float(r["metric_value"]))
    segs = sorted(set(ok) | set(mal))
    filas = []
    for t in segs:
        ls = sorted(lat[t])
        p95 = ls[int(0.95 * (len(ls) - 1))] if ls else 0.0
        filas.append((t - t0, ok[t], mal[t], p95))
    return filas


def grafica_escala(med, archivo):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 10})
    fig, ax = plt.subplots(figsize=(7.2, 4.2), dpi=160)
    fig.patch.set_facecolor(FONDO)
    ax.set_facecolor(FONDO)
    ns = sorted({n for (_, n) in med})
    ax.plot(ns, ns, color=GRID, linewidth=1.5, linestyle="--", label="Escalamiento ideal", zorder=2)
    for i, modo in enumerate(("cache", "sin-cache")):
        base = med.get((modo, 1))
        if not base:
            continue
        pts = [(n, med[(modo, n)]["rps_ok"] / base["rps_ok"]) for n in ns if (modo, n) in med]
        xs, ys = zip(*pts)
        ax.plot(xs, ys, color=SERIE[i], linewidth=2, marker="o", markersize=6, markeredgecolor=FONDO,
                markeredgewidth=2, label=ETQ[modo], zorder=3)
        ax.annotate(f"×{num(ys[-1], 2)}", (xs[-1], ys[-1]), textcoords="offset points", xytext=(6, 0),
                    va="center", fontsize=8.5, color=TXT2)
    ax.set_title("Load Balancer · capacidad relativa a 1 réplica", loc="left", fontsize=12, color=TXT1,
                 fontweight="bold", pad=26)
    ax.legend(frameon=False, loc="lower left", bbox_to_anchor=(0, 1.0), ncol=3, fontsize=8.5, labelcolor=TXT1)
    ax.set_xlabel("Réplicas del Servicio de Ranking detrás del balanceador", color=TXT2)
    ax.set_ylabel("Peticiones exitosas/s (× la de 1 réplica)", color=TXT2)
    ax.set_xticks(ns)
    ax.set_ylim(bottom=0)
    ax.set_xlim(right=max(ns) + 0.35)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.tick_params(colors=TXT2, length=0)
    for s in ax.spines.values():
        s.set_visible(False)
    ax.spines["bottom"].set_visible(True)
    ax.spines["bottom"].set_color(GRID)
    fig.text(0.01, 0.01, "Mediana de las repeticiones de 30 s. Entrada por https://localhost.", fontsize=7.5, color=TXT2)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(archivo, facecolor=FONDO)
    plt.close(fig)


def grafica_failover(filas, kill_seg, titulo, archivo):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 10})
    fig, ax = plt.subplots(figsize=(7.2, 4.2), dpi=160)
    fig.patch.set_facecolor(FONDO)
    ax.set_facecolor(FONDO)
    xs = [f[0] for f in filas]
    ax.plot(xs, [f[1] for f in filas], color=SERIE[0], linewidth=2, label="Respuestas exitosas/s", zorder=3)
    ax.plot(xs, [f[2] for f in filas], color=SERIE[1], linewidth=2, label="Respuestas con error/s", zorder=3)
    ax.axvline(kill_seg, color=TXT2, linewidth=1, linestyle="--", zorder=2)
    ax.annotate("se detiene una réplica", (kill_seg, ax.get_ylim()[1] * 0.08), textcoords="offset points",
                xytext=(6, 0), fontsize=8.5, color=TXT2,
                bbox={"boxstyle": "round,pad=0.2", "fc": FONDO, "ec": "none"})
    ax.set_title(titulo, loc="left", fontsize=12, color=TXT1, fontweight="bold", pad=26)
    ax.legend(frameon=False, loc="lower left", bbox_to_anchor=(0, 1.0), ncol=2, fontsize=8.5, labelcolor=TXT1)
    ax.set_xlabel("Segundos desde el inicio de la carga", color=TXT2)
    ax.set_ylabel("Peticiones por segundo", color=TXT2)
    ax.set_ylim(bottom=0)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.tick_params(colors=TXT2, length=0)
    for s in ax.spines.values():
        s.set_visible(False)
    ax.spines["bottom"].set_visible(True)
    ax.spines["bottom"].set_color(GRID)
    fig.text(0.01, 0.01, "3 réplicas detrás del balanceador; una se detiene (docker stop -t 0) en plena carga.",
             fontsize=7.5, color=TXT2)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(archivo, facecolor=FONDO)
    plt.close(fig)


RODILLA = re.compile(r"^rodilla-(?P<modo>cache|sin-cache)-n(?P<n>\d+)-v(?P<v>\d+)-r(?P<rep>\d+)\.json$")


def grafica_curva(med, series, metrica, titulo, eje_y, archivo, rodillas):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 10})
    fig, ax = plt.subplots(figsize=(7.2, 4.2), dpi=160)
    fig.patch.set_facecolor(FONDO)
    ax.set_facecolor(FONDO)
    todos = set()
    for i, (modo, n, etq) in enumerate(series):
        pts = sorted((v, r[metrica]) for (mo, nn, v), r in med.items() if mo == modo and nn == n)
        if not pts:
            continue
        xs, ys = zip(*pts)
        todos |= set(xs)
        ax.plot(xs, ys, color=SERIE[i], linewidth=2, marker="o", markersize=6, markeredgecolor=FONDO,
                markeredgewidth=2, label=etq, zorder=3)
        ax.annotate(num(ys[-1], 0 if metrica == "rps_ok" else 1), (xs[-1], ys[-1]), textcoords="offset points",
                    xytext=(6, 0), va="center", fontsize=8.5, color=TXT2)
        k = rodillas.get((modo, n))
        if k:
            yk = dict(pts)[k]
            ax.annotate("rodilla", (k, yk), textcoords="offset points", xytext=(0, -18), ha="center",
                        fontsize=8.5, color=TXT1, arrowprops={"arrowstyle": "-", "color": TXT2, "lw": 0.8},
                        bbox={"boxstyle": "round,pad=0.2", "fc": FONDO, "ec": "none"})
    if not todos:
        plt.close(fig)
        return
    if max(todos) > 100:
        # Por encima de 100 conexiones simultáneas por IP el gateway rechaza a propósito (limit_conn)
        ax.axvspan(100, max(todos) * 1.12, color=GRID, alpha=0.45, zorder=1, lw=0)
        ax.text(100 + (max(todos) - 100) * 0.04, 0.03, "límite del gateway:\n100 conexiones por IP", transform=ax.get_xaxis_transform(),
                fontsize=7.5, color=TXT2, va="bottom")
    ax.set_title(titulo, loc="left", fontsize=12, color=TXT1, fontweight="bold", pad=26)
    ax.legend(frameon=False, loc="lower left", bbox_to_anchor=(0, 1.0), ncol=3, fontsize=8.5, labelcolor=TXT1)
    ax.set_xlabel("Usuarios virtuales simultáneos (VU)", color=TXT2)
    ax.set_ylabel(eje_y, color=TXT2)
    ax.set_xticks(sorted(todos))
    ax.set_ylim(bottom=0)
    ax.set_xlim(right=max(todos) * 1.12)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.tick_params(colors=TXT2, length=0)
    for sp in ax.spines.values():
        sp.set_visible(False)
    ax.spines["bottom"].set_visible(True)
    ax.spines["bottom"].set_color(GRID)
    fig.text(0.01, 0.01, "Ranking detrás del balanceador, entrada por https://localhost. Mediana de 2 corridas de 30 s.",
             fontsize=7.5, color=TXT2)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(archivo, facecolor=FONDO)
    plt.close(fig)


def rodilla(carpeta: Path):
    filas = []
    for f in sorted(carpeta.glob("rodilla-*.json")):
        m = RODILLA.match(f.name)
        if m:
            fila = {"archivo": f.name, "modo": m["modo"], "replicas": int(m["n"]), "vus": int(m["v"]), "rep": int(m["rep"])}
            fila.update(metricas(f))
            filas.append(fila)
    if not filas:
        return False
    with open(carpeta / "resumen_rodilla.csv", "w", newline="", encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=list(filas[0].keys()))
        w.writeheader()
        w.writerows(filas)
    g = defaultdict(list)
    for f in filas:
        g[(f["modo"], f["replicas"], f["vus"])].append(f)
    med = {k: {c: statistics.median(x[c] for x in fs) for c in ("rps_ok", "p50_ms", "p95_ms", "p99_ms", "errores_pct")}
           for k, fs in g.items()}
    # Rodilla: primer nivel en que duplicar (o más) los usuarios sube la capacidad menos de un 10 %.
    rodillas, md = {}, ["# Rodilla de la curva de carga (mediana de las repeticiones)\n"]
    for modo, n in sorted({(k[0], k[1]) for k in med}):
        niveles = sorted(v for (mo, nn, v) in med if mo == modo and nn == n)
        md += [f"\n## {ETQ[modo]} · {n} réplica(s)\n",
               "| Usuarios | Peticiones exitosas/s | Cambio frente al nivel anterior | p50 (ms) | p95 (ms) | p99 (ms) | Errores |",
               "|---:|---:|---:|---:|---:|---:|---:|"]
        prev = None
        for v in niveles:
            r = med[(modo, n, v)]
            cambio = "—" if prev is None else f"{'+' if r['rps_ok'] >= prev else ''}{num(100 * (r['rps_ok'] - prev) / prev, 1)} %"
            if prev is not None and (modo, n) not in rodillas and r["rps_ok"] < prev * 1.10:
                rodillas[(modo, n)] = anterior
            md.append(f"| {v} | {num(r['rps_ok'])} | {cambio} | {num(r['p50_ms'], 2)} | {num(r['p95_ms'], 2)} | "
                      f"{num(r['p99_ms'], 2)} | {num(r['errores_pct'], 2)} % |")
            prev, anterior = r["rps_ok"], v
        k = rodillas.get((modo, n))
        md.append(f"\n**Rodilla:** {'en ' + str(k) + ' usuarios (desde ahí la capacidad crece menos de un 10 %)' if k else 'no aparece en el rango probado'}.")
    (carpeta / "tablas_rodilla.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    gdir = carpeta / "graficas"
    gdir.mkdir(exist_ok=True)
    serie_c = [("cache", 1, "Con caché · 1 réplica"), ("cache", 3, "Con caché · 3 réplicas")]
    grafica_curva(med, serie_c, "rps_ok", "Rodilla · ranking con caché · peticiones exitosas/s", "Peticiones exitosas por segundo",
                  gdir / "rodilla_cache_rps.png", rodillas)
    grafica_curva(med, serie_c, "p95_ms", "Rodilla · ranking con caché · latencia p95", "Latencia p95 (ms)",
                  gdir / "rodilla_cache_p95.png", {})
    serie_s = [("sin-cache", 1, "Sin caché · 1 réplica")]
    grafica_curva(med, serie_s, "rps_ok", "Rodilla · ranking sin caché · peticiones exitosas/s", "Peticiones exitosas por segundo",
                  gdir / "rodilla_sin_cache_rps.png", rodillas)
    print(f"{len(filas)} corridas de rodilla -> {carpeta / 'tablas_rodilla.md'}")
    return True


def main():
    if len(sys.argv) != 2:
        sys.exit("Uso: python perf/http/resumir_lb.py perf/http/resultados/<fecha>-lb")
    carpeta = Path(sys.argv[1])
    if rodilla(carpeta) and not list(carpeta.glob("lb-*.json")):
        return
    man = leer_manifiesto(carpeta)
    filas = []
    for f in sorted(carpeta.glob("lb-ranking-*.json")):
        m = NOMBRE.match(f.name)
        if not m:
            continue
        fila = {"archivo": f.name, "modo": m["modo"], "replicas": int(m["n"]), "rep": int(m["rep"])}
        fila.update(metricas(f))
        fila["ips_dns"] = man.get(f.name, {}).get("ips_dns", "")
        fila["reparto"] = man.get(f.name, {}).get("reparto", "")
        filas.append(fila)
    if filas:
        with open(carpeta / "resumen_lb.csv", "w", newline="", encoding="utf-8") as fh:
            w = csv.DictWriter(fh, fieldnames=list(filas[0].keys()))
            w.writeheader()
            w.writerows(filas)

    grupos = defaultdict(list)
    for f in filas:
        grupos[(f["modo"], f["replicas"])].append(f)
    med = {}
    for k, fs in grupos.items():
        med[k] = {c: statistics.median(x[c] for x in fs) for c in ("rps_ok", "p50_ms", "p95_ms", "p99_ms", "errores_pct")}
        med[k]["reparto"] = reparto_pct(fs[-1]["reparto"])
        # Réplicas que de verdad recibieron tráfico, según el log del balanceador
        med[k]["ips_dns"] = len([p for p in fs[-1]["reparto"].split(";") if "=" in p])

    md = ["# Load Balancer · resultados (mediana de las repeticiones)\n",
          "| Configuración | Réplicas | Réplicas con tráfico (log del LB) | Peticiones exitosas/s | × frente a 1 réplica | p50 (ms) | p95 (ms) | p99 (ms) | Errores | Reparto entre réplicas |",
          "|---|---:|---:|---:|---:|---:|---:|---:|---:|---|"]
    for modo in ("cache", "sin-cache"):
        for n in sorted(n for (mo, n) in med if mo == modo):
            r = med[(modo, n)]
            base = med.get((modo, 1), r)["rps_ok"] or 1
            md.append(f"| {ETQ[modo]} | {n} | {r['ips_dns']} | {num(r['rps_ok'])} | ×{num(r['rps_ok'] / base, 2)} | "
                      f"{num(r['p50_ms'], 2)} | {num(r['p95_ms'], 2)} | {num(r['p99_ms'], 2)} | {num(r['errores_pct'], 2)} % | {r['reparto']} |")

    g = carpeta / "graficas"
    g.mkdir(exist_ok=True)
    if med:
        grafica_escala(med, g / "lb_escalamiento.png")

    md += ["\n## Failover (3 réplicas, una se detiene en plena carga)\n",
           "| Configuración | Peticiones | Exitosas/s | Errores (k6) | Respuestas 5xx del balanceador | p95 (ms) | p99 (ms) | Segundos con errores |",
           "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for modo in ("cache", "sin-cache"):
        js = carpeta / f"lb-failover-{modo}-n3.json"
        if not js.exists():
            continue
        r = metricas(js)
        ev = {}
        evf = carpeta / f"lb-failover-{modo}-n3.evento.json"
        if evf.exists():
            ev = json.loads(evf.read_text(encoding="utf-8-sig"))
        tl = []
        cz = carpeta / f"lb-failover-{modo}-n3.csv.gz"
        if cz.exists():
            tl = linea_tiempo(cz)
            with open(carpeta / f"lb-failover-{modo}-n3.timeline.csv", "w", newline="", encoding="utf-8") as fh:
                w = csv.writer(fh)
                w.writerow(["segundo", "exitosas", "con_error", "p95_ms_exitosas"])
                w.writerows([(s, o, m, round(p, 2)) for s, o, m, p in tl])
            grafica_failover(tl, int(ev.get("segundo", 20)), f"Failover del balanceador · {ETQ[modo].lower()}",
                             g / f"lb_failover_{modo.replace('-', '_')}.png")
        seg_err = sum(1 for _, _, m, _ in tl if m > 0)
        md.append(f"| {ETQ[modo]} | {r['peticiones']} | {num(r['rps_ok'])} | {num(r['errores_pct'], 3)} % | "
                  f"{ev.get('respuestas_5xx_lb', '—')} | {num(r['p95_ms'], 2)} | {num(r['p99_ms'], 2)} | {seg_err} |")
    (carpeta / "tablas_lb.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    print(f"{len(filas)} corridas -> {carpeta / 'tablas_lb.md'}, {g}")


if __name__ == "__main__":
    main()
