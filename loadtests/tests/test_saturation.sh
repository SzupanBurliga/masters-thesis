#!/usr/bin/env bash
# analysis/saturation.py (punkty nasycenia A1 -> make_rates.sh -> rates_gcp.env) pomija przebiegi bez _meta.json
# z k6_exit 0: po kodzie 128 na GCP (2 XII 2026) punkty k6 istniały bez _meta.json i trafiłyby do punktów nasycenia.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PY=${PY:-$HOME/venv-thesis/bin/python}
[ -x "$PY" ] || { echo "pominięty: brak $PY (venv z pandas)"; exit 0; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "BŁĄD  $1: oczekiwano [$2], jest [$3]"; fail=1; fi; }
rc() { "$PY" -c "import sys; sys.path.insert(0, '$ROOT/analysis'); from saturation import run_complete; print(run_complete('$TMP/$1_points.csv.gz'))"; }

touch "$TMP/bez_meta_points.csv.gz"
touch "$TMP/ok_points.csv.gz"; echo '{"k6_exit":0,"rep":1}' > "$TMP/ok_meta.json"
touch "$TMP/k6fail_points.csv.gz"; echo '{"k6_exit":99}' > "$TMP/k6fail_meta.json"
touch "$TMP/zly_points.csv.gz"; echo '{"k6_exit":0' > "$TMP/zly_meta.json"
check "run_complete: punkty bez _meta.json" False "$(rc bez_meta)"
check "run_complete: _meta.json z k6_exit 0" True "$(rc ok)"
check "run_complete: _meta.json z k6_exit 99" False "$(rc k6fail)"
check "run_complete: uszkodzony _meta.json" False "$(rc zly)"
exit $fail
