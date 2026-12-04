#!/usr/bin/env bash
# make_rates.sh [--ceil-as-sat] <env> [plik_wyjściowy] — punkty nasycenia C0 z ramp A1 (analysis/saturation.py) do pliku
# SAT_<IFACE>_<OP>. Reguła jak lokalnie (loadtests/rates.env): minimum z powtórzeń, zaokrąglone w dół do 10 RPS.
# Punkt nasycenia przebiegu = sat_rps z saturation.py, czyli zdrowa przepustowość (najwyższy RPS przed początkiem
# nasycenia; od 4 XII 2026, wcześniej RPS pierwszego złego okna, dziś kolumna first_bad_rps).
# Kod 4: któryś przebieg nie nasycił się do sufitu rampy (trzeba powtórzyć A1 z wyższym A1_O1_MAX / A1_O3_MAX) albo
# brakuje przebiegów; wtedy plik NIE jest zapisywany. Przykład (na generatorze): loadtests/make_rates.sh gcp loadtests/rates_gcp.env
# --ceil-as-sat (tylko RĘCZNIE, po przejrzeniu wyników; remote_run.sh go nie używa): przebieg bez nasycenia liczy się
# jako nasycony na suficie rampy (params.MAXRATE z _meta.json), czyli SAT = min(punkty nasycenia, sufit). Taka linia
# dostaje w pliku komentarz "SUFIT rampy (--ceil-as-sat)": to dolne ograniczenie przepustowości, nie punkt nasycenia.
# Brak przebiegów albo sufitu w _meta.json nadal daje kod 4.
set -euo pipefail
cd "$(dirname "$0")/.."
CEIL=0; [ "${1:-}" = --ceil-as-sat ] && { CEIL=1; shift; }
ENVNAME=${1:?env}; OUTF=${2:-loadtests/rates_${ENVNAME}.env}
PY=${PY:-$HOME/venv-thesis/bin/python}
for op in O1 O3; do "$PY" analysis/saturation.py "$ENVNAME" seria_a "${op}_ramp" C0 > "results/${ENVNAME}/saturation_${op}_C0.txt"; done
source loadtests/lib/runlib.sh; bench_commit  # COMMIT: z git lub z .bench_commit (kopia bez .git na GCP)
"$PY" -I - "$ENVNAME" "$OUTF" "${COMMIT:0:7}" "$CEIL" <<'PY'
import json, sys, math
from pathlib import Path
import pandas as pd
env, outf, commit, ceil_as_sat = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
root = Path("results") / env
lines, problems, ceil_used = [], [], []


def ceiling(iface, op, rep):
    """Sufit rampy przebiegu (params.MAXRATE z _meta.json) albo None."""
    try:
        m = json.loads((root / "seria_a" / f"{iface}_{op}_ramp_C0_{int(rep)}_meta.json").read_text())
        return float(m["params"]["MAXRATE"])
    except (OSError, ValueError, KeyError, TypeError):
        return None


for op in ("O1", "O3"):
    s = pd.read_csv(root / f"seria_a_saturation_{op}_ramp_summary.csv")
    for iface in ("rest", "graphql", "grpc"):
        r = s[s.iface == iface]
        if len(r) < 2:
            problems.append(f"{iface} {op}: {len(r)} przebiegów (oczekiwane >= 2)")
            continue
        if r.sat_rps.isna().any() and not ceil_as_sat:
            problems.append(f"{iface} {op}: brak nasycenia do sufitu rampy (peak {int(r.peak_rps.max())} RPS)")
            continue
        vals, notes = [], []
        for _, x in r.iterrows():
            if pd.isna(x.sat_rps):
                c = ceiling(iface, op, x.rep)
                if c is None:
                    problems.append(f"{iface} {op} powt. {int(x.rep)}: brak nasycenia i brak sufitu (params.MAXRATE) w _meta.json")
                    break
                vals.append(c); notes.append(f"sufit {int(c)} (peak {int(x.peak_rps)})")
            else:
                vals.append(x.sat_rps); notes.append(str(int(x.sat_rps)))
        else:
            sat = int(math.floor(min(vals) / 10) * 10)
            unsat = r.sat_rps.isna().any()
            mark = " SUFIT rampy (--ceil-as-sat): brak nasycenia, SAT = sufit, nie punkt nasycenia;" if unsat else ""
            lines.append(f"SAT_{iface.upper()}_{op}={sat}   #{mark} powt.: {', '.join(notes)}")
            if unsat:
                ceil_used.append(f"SAT_{iface.upper()}_{op}={sat}")
if problems:
    print("NIE zapisuję " + outf + ":\n  " + "\n  ".join(problems), file=sys.stderr)
    sys.exit(4)
head = (f"# Punkty nasycenia C0 (RPS) z kalibracji A1 w środowisku {env} (analysis/saturation.py, make_rates.sh):\n"
        f"# zdrowa przepustowość (sat_rps), minimum z powtórzeń, zaokrąglone w dół do 10 RPS; commit {commit}.\n")
if ceil_used:
    head += f"# UWAGA: --ceil-as-sat; sufit rampy zamiast punktu nasycenia w: {', '.join(ceil_used)}\n"
    print("UWAGA (--ceil-as-sat): SAT = sufit rampy w " + ", ".join(ceil_used), file=sys.stderr)
tail = "\n# Seria D, GraphQL: siła napastnika (jak w loadtests/rates.env)\nATTACK_RATE_D_GRAPHQL=50\n"
Path(outf).write_text(head + "\n".join(lines) + "\n" + tail)
print(Path(outf).read_text())
PY
