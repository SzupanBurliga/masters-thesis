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

# windows(): strumieniowo (gzip -dc | grep, porcje), tylko *_req_duration; poprawne = expected_response true albo gRPC status 0
{
  echo "metric_name,timestamp,metric_value,check,error,error_code,expected_response,group,method,name,proto,scenario,service,status"
  for t in 1000 1001 1005 1009; do
    echo "http_reqs,$t,1,,,,true,,GET,x,HTTP/1.1,ramp,,200"
    echo "http_req_duration,$t,2.0,,,,true,,GET,x,HTTP/1.1,ramp,,200"
  done
  echo 'http_req_duration,1003,99.0,,"dial tcp: a, b",1211,false,,GET,x,HTTP/1.1,ramp,,0'
  echo "grpc_req_duration,1012,4.0,,,,,,,,,ramp,svc,0"
  echo "grpc_req_duration,1013,50.0,,,,,,,,,ramp,svc,14"
  echo "http_req_duration,1015,6.0,,,,true,,GET,x,HTTP/1.1,ramp,,200"
} | gzip > "$TMP/syn_points.csv.gz"
win() { "$PY" -c "import sys; sys.path.insert(0, '$ROOT/analysis'); from saturation import windows
g = windows('$TMP/syn_points.csv.gz'); print(' '.join(f'{w}:{r.rps:g}/{r.ok_frac:g}/{r.p50:g}/{int(r.t0)}' for w, r in g.iterrows()))"; }
check "windows: okna 10 s od pierwszego żądania (rps/ok_frac/p50/t0), błędy i gRPC status != 0 poza p50" \
  "0:0.5/0.8/2/1000 10:0.3/0.666667/5/1010" "$(win)"
exit $fail
