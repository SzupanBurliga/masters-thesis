"""Punkt nasycenia z przebiegów rampowych (A1): python analysis/saturation.py <env> <seria> [tag_glob] [konfiguracja=C0]

Dla każdego przebiegu liczy w oknach 10 s: RPS, odsetek poprawnych odpowiedzi, p50 i p95 (z poprawnych).
Okno uznajemy za "złe", gdy poprawnych < 99% albo p50 > max(5 * baza_p50, 10 ms); baza = mediana p50 z okien 2-4.
Kryterium po medianie, bo pojedyncze skoki p95 (ogon) nie oznaczają nasycenia; kolejka = trwały wzrost p50.
Punkt nasycenia = RPS pierwszego z NSUS kolejnych złych okien; brak = "nie nasycony" (sufit rampy przy zdrowej medianie).
Okna po przerwie > 60 s (zbłąkane znaczniki czasu) są odrzucane.
Pomijane są przebiegi bez <wynik>_meta.json z k6_exit 0 (przerwane albo niedokończone, np. kod 128 przed zapisem
_meta.json na GCP 2 XII 2026): ich punkty k6 mogą istnieć, ale przebieg jest do powtórzenia (run_blocks.sh / done_run).
Wypisuje tabele i zapisuje <results>/<env>/<seria>_saturation_<tag>_windows.csv (okna; t0 = początek okna w czasie
uniksowym, do zestawienia z docker stats i vmstat w sat_bottleneck.py) oraz _summary.csv (przebiegi);
dla konfiguracji innej niż C0 nazwy mają dopisek _<konfiguracja> (np. ..._O1_ramp_C2_summary.csv).
Pamięć: jeden plik punktów na raz, tylko wiersze *_req_duration, porcjami (points.latency_rows); największa rampa < 1 GB RAM.
"""
import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parent))
from points import latency_rows  # noqa: E402

RESULTS = Path(__file__).resolve().parent.parent / "results"
WIN = 10
NSUS = 3


def windows(path):
    """Okna WIN s od pierwszego żądania: rps, ok_frac, p50, p95 (z poprawnych) i t0 (początek okna, czas uniksowy)."""
    d = latency_rows(path)
    t_min = int(d.t.min())
    d["w"] = ((d.t - t_min) // WIN * WIN).astype("int64")
    rows = {}
    for w, x in d.groupby("w", sort=True):
        ms = x.ms.to_numpy()[x.ok.to_numpy()].astype("float64")
        rows[w] = {"rps": len(x) / WIN, "ok_frac": float(x.ok.mean()),
                   "p50": float(np.median(ms)) if len(ms) else np.nan,
                   "p95": float(np.percentile(ms, 95)) if len(ms) else np.nan, "t0": t_min + int(w)}
    del d
    g = pd.DataFrame.from_dict(rows, orient="index")
    g.index.name = "w"
    gap = g.index.to_series().diff().fillna(0) > 60
    if gap.any():
        g = g.iloc[: int(np.argmax(gap.values))]
    return g


def host_cpu_max(path):
    """Maks. zajętość CPU maszyny (100 - id) z vmstat -t; pierwsza linia danych (średnia od startu) pominięta."""
    vals = []
    for line in path.read_text().splitlines()[3:]:
        f = line.split()
        if len(f) >= 15 and f[14].isdigit():
            vals.append(100 - int(f[14]))
    return max(vals) if vals else np.nan


def run_complete(points_path):
    """True, gdy przebieg ma _meta.json z k6_exit 0 (jak done_run w loadtests/lib/runlib.sh)."""
    meta = Path(str(points_path).replace("_points.csv.gz", "_meta.json"))
    try:
        return json.loads(meta.read_text()).get("k6_exit") == 0
    except (OSError, ValueError):
        return False


def first_sustained(bad):
    run = bad.rolling(NSUS).sum() == NSUS
    return int(np.argmax(run.values)) - NSUS + 1 if run.any() else None


def main():
    env, seria = sys.argv[1], sys.argv[2]
    tag = sys.argv[3] if len(sys.argv) > 3 else "ramp"
    cfg = sys.argv[4] if len(sys.argv) > 4 else "C0"
    suffix = "" if cfg == "C0" else f"_{cfg}"
    d = RESULTS / env / seria
    summ, allw = [], []
    for f in sorted(d.glob(f"*_{tag}_{cfg}_*_points.csv.gz")):
        if not run_complete(f):
            print(f"pomijam {f.name}: brak _meta.json z k6_exit 0 (przebieg niedokończony)", file=sys.stderr)
            continue
        iface, op, *_ , rep = f.name.replace("_points.csv.gz", "").split("_")
        g = windows(f)
        base = g.p50.iloc[1:4].median()
        lim = max(5 * base, 10)
        bad = (g.ok_frac < 0.99) | (g.p50 > lim)
        i = first_sustained(bad)
        first_bad = g.rps.iloc[i] if i is not None else np.nan
        good = g.iloc[:i] if i is not None else g
        host = d / f.name.replace("_points.csv.gz", "_hostcpu.txt")
        hostcpu = np.nan
        if host.exists():
            hostcpu = host_cpu_max(host)
        summ.append(dict(iface=iface, op=op, config=cfg, rep=rep, base_p50_ms=round(base, 2), p50_limit_ms=round(lim, 1),
                         max_healthy_rps=round(good.rps.max()), sat_rps=round(first_bad) if i is not None else np.nan, first_bad_rps=first_bad,
                         peak_rps=round(g.rps.max()), min_ok_frac=round(g.ok_frac.min(), 4),
                         host_cpu_max_pct=hostcpu))
        g = g.assign(iface=iface, op=op, rep=rep, bad=bad)
        allw.append(g.reset_index())
    if not summ:
        sys.exit(f"brak kompletnych przebiegów *_{tag}_{cfg}_* w {d} (z _meta.json, k6_exit 0)")
    s = pd.DataFrame(summ)
    print(s.to_string(index=False))
    print(s.groupby(["iface", "op"])[["max_healthy_rps", "sat_rps", "peak_rps"]].mean().round())
    s.to_csv(RESULTS / env / f"{seria}_saturation_{tag}{suffix}_summary.csv", index=False)
    pd.concat(allw).to_csv(RESULTS / env / f"{seria}_saturation_{tag}{suffix}_windows.csv", index=False)


if __name__ == "__main__":
    main()
