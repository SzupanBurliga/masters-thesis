"""Kto wyznaczył punkt nasycenia rampy A1: aplikacja, baza czy generator?

Użycie: python analysis/sat_bottleneck.py <env> <op> [konfiguracja ...]   (np. gcp O1 C0 C2)

Wymaga wyników analysis/saturation.py (<env>/seria_a_saturation_<op>_ramp[_<cfg>]_windows.csv i _summary.csv).
Dla każdego przebiegu z punktem nasycenia bierze okno początku nasycenia (pierwsze z NSUS kolejnych złych okien 10 s)
i okno przed nim (razem 20 s; sat_rps = zdrowa przepustowość, first_bad_rps = RPS pierwszego złego okna) i liczy w tym czasie:
  - CPU aplikacji: średnie cpu_perc z docker stats (*_resources.csv), w % jednego rdzenia, oraz w % limitu APP_CPUS;
  - CPU Postgresa (*_pg_resources.csv), w % jednego rdzenia;
  - CPU generatora: średnia zajętość (100 - id) z vmstat generatora (*_gencpu.txt, co 5 s), w % całej maszyny.
Werdykt: "serwer" gdy CPU aplikacji >= APP_LIMIT (domyślnie 90%) limitu; "generator?" gdy nie, a CPU generatora
>= GEN_LIMIT (domyślnie 60%, jak bramka w run_blocks.sh); inaczej "niejasne". Czas okien: kolumna t0 z pliku okien
(czas uniksowy początku okna, saturation.py), docker stats ma czas uniksowy, vmstat czas UTC. Plików punktów k6 nie czyta.
Wyjście: tabela na stdout i <env>/seria_a_bottleneck_<op>.csv.
"""
import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parent))
from saturation import NSUS, RESULTS, WIN, first_sustained  # noqa: E402

APP_LIMIT = 90.0
GEN_LIMIT = 60.0


def docker_cpu(path, t0, t1):
    if not path.exists():
        return np.nan
    d = pd.read_csv(path, usecols=["ts", "cpu_perc"])
    d = d[(d.ts >= t0) & (d.ts < t1)]
    return float(d.cpu_perc.str.rstrip("%").astype(float).mean()) if len(d) else np.nan


def vmstat_busy(path, t0, t1):
    if not path.exists():
        return np.nan
    vals = []
    for line in path.read_text().splitlines()[3:]:  # pierwsza linia danych = średnia od startu systemu
        f = line.split()
        if len(f) < 17 or not f[14].isdigit():
            continue
        ts = pd.Timestamp(f"{f[-2]} {f[-1]}", tz="UTC").timestamp()
        if t0 <= ts < t1 + 5:  # próbka vmstat podsumowuje 5 s przed swoim znacznikiem
            vals.append(100 - int(f[14]))
    return float(np.mean(vals)) if vals else np.nan


def verdict(app_pct_limit, gen):
    if app_pct_limit >= APP_LIMIT:
        return "serwer"
    if gen >= GEN_LIMIT:
        return "generator?"
    return "niejasne"


def main():
    env, op = sys.argv[1], sys.argv[2]
    cfgs = sys.argv[3:] or ["C0"]
    d = RESULTS / env / "seria_a"
    rows = []
    for cfg in cfgs:
        suf = "" if cfg == "C0" else f"_{cfg}"
        wpath = RESULTS / env / f"seria_a_saturation_{op}_ramp{suf}_windows.csv"
        if not wpath.exists():
            sys.exit(f"brak {wpath} (najpierw analysis/saturation.py {env} seria_a {op}_ramp {cfg})")
        win = pd.read_csv(wpath)
        if "t0" not in win:
            sys.exit(f"{wpath} bez kolumny t0 (starsza wersja saturation.py): przelicz analysis/saturation.py {env} seria_a {op}_ramp {cfg}")
        for (iface, rep), g in win.groupby(["iface", "rep"]):
            base = d / f"{iface}_{op}_ramp_{cfg}_{rep}"
            meta = json.loads(Path(f"{base}_meta.json").read_text())
            cpus = meta.get("app_cpus", 2)
            g = g.reset_index(drop=True)
            i = first_sustained(g.bad.astype(bool))
            row = dict(iface=iface, config=cfg, rep=rep, ceiling=meta["params"].get("MAXRATE"),
                       gen_p90_run=meta.get("gen_cpu_busy_p90"))
            if i is None:
                rows.append(row | dict(sat_rps=np.nan, first_bad_rps=np.nan, verdict="bez nasycenia"))
                continue
            a = int(g.t0.iloc[i]) - WIN
            b = a + 2 * WIN
            app = docker_cpu(Path(f"{base}_resources.csv"), a, b)
            pg = docker_cpu(Path(f"{base}_pg_resources.csv"), a, b)
            gen = vmstat_busy(Path(f"{base}_gencpu.txt"), a, b)
            app_lim = app / cpus
            sat = g.rps.iloc[:i].max() if i > 0 else g.rps.iloc[i]  # zdrowa przepustowość, jak saturation.saturation_point
            rows.append(row | dict(sat_rps=round(sat), first_bad_rps=round(g.rps.iloc[i]), app_cpu_pct=round(app, 1), app_pct_of_limit=round(app_lim, 1),
                                   pg_cpu_pct=round(pg, 1), gen_cpu_pct=round(gen, 1), verdict=verdict(app_lim, gen)))
    out = pd.DataFrame(rows)
    pd.set_option("display.width", 200)
    print(f"okno: punkt nasycenia ({NSUS} kolejne złe okna {WIN} s) i okno przed nim; CPU aplikacji/bazy w % rdzenia, "
          f"generatora w % maszyny; werdykt: serwer = aplikacja >= {APP_LIMIT:.0f}% limitu, generator? = generator >= {GEN_LIMIT:.0f}%")
    print(out.to_string(index=False))
    out.to_csv(RESULTS / env / f"seria_a_bottleneck_{op}.csv", index=False)


if __name__ == "__main__":
    main()
