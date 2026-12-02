#!/usr/bin/env bash
# make_rates.sh <env> [plik_wyjściowy] — punkty nasycenia C0 z ramp A1 (analysis/saturation.py) do pliku SAT_<IFACE>_<OP>.
# Reguła jak lokalnie (loadtests/rates.env): minimum z powtórzeń, zaokrąglone w dół do 10 RPS.
# Kod 4: któryś przebieg nie nasycił się do sufitu rampy (trzeba powtórzyć A1 z wyższym A1_O1_MAX / A1_O3_MAX) albo
# brakuje przebiegów; wtedy plik NIE jest zapisywany. Przykład (na generatorze): loadtests/make_rates.sh gcp loadtests/rates_gcp.env
set -euo pipefail
cd "$(dirname "$0")/.."
ENVNAME=${1:?env}; OUTF=${2:-loadtests/rates_${ENVNAME}.env}
PY=${PY:-$HOME/venv-thesis/bin/python}
for op in O1 O3; do "$PY" analysis/saturation.py "$ENVNAME" seria_a "${op}_ramp" C0 > "results/${ENVNAME}/saturation_${op}_C0.txt"; done
source loadtests/lib/runlib.sh; bench_commit  # COMMIT: z git lub z .bench_commit (kopia bez .git na GCP)
"$PY" -I - "$ENVNAME" "$OUTF" "${COMMIT:0:7}" <<'PY'
import sys, math
from pathlib import Path
import pandas as pd
env, outf, commit = sys.argv[1], sys.argv[2], sys.argv[3]
root = Path("results") / env
lines, problems = [], []
for op in ("O1", "O3"):
    s = pd.read_csv(root / f"seria_a_saturation_{op}_ramp_summary.csv")
    for iface in ("rest", "graphql", "grpc"):
        r = s[s.iface == iface]
        if len(r) < 2:
            problems.append(f"{iface} {op}: {len(r)} przebiegów (oczekiwane >= 2)")
            continue
        if r.sat_rps.isna().any():
            problems.append(f"{iface} {op}: brak nasycenia do sufitu rampy (peak {int(r.peak_rps.max())} RPS)")
            continue
        sat = int(math.floor(r.sat_rps.min() / 10) * 10)
        lines.append(f"SAT_{iface.upper()}_{op}={sat}   # powt.: {', '.join(str(int(x)) for x in r.sat_rps)}")
if problems:
    print("NIE zapisuję " + outf + ":\n  " + "\n  ".join(problems), file=sys.stderr)
    sys.exit(4)
head = (f"# Punkty nasycenia C0 (RPS) z kalibracji A1 w środowisku {env} (analysis/saturation.py, make_rates.sh):\n"
        f"# minimum z powtórzeń, zaokrąglone w dół do 10 RPS; commit {commit}.\n")
tail = "\n# Seria D, GraphQL: siła napastnika (jak w loadtests/rates.env)\nATTACK_RATE_D_GRAPHQL=50\n"
Path(outf).write_text(head + "\n".join(lines) + "\n" + tail)
print(Path(outf).read_text())
PY
