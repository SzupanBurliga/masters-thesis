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

# load.cpu_per_request (A2): CPU aplikacji w oknie pomiaru [WARMUP, WARMUP+DURATION) od pierwszego żądania / poprawne RPS
{
  echo "metric_name,timestamp,metric_value,check,error,error_code,expected_response,group,method,name,proto,scenario,service,status"
  echo "http_req_duration,2000,1.0,,,,true,,GET,x,HTTP/1.1,measure,,200"                     # rozgrzewka (t=0)
  for t in $(seq 2010 2019); do for k in 1 2 3 4 5; do echo "http_req_duration,$t,1.0,,,,true,,GET,x,HTTP/1.1,measure,,200"; done; done
  echo "http_req_duration,2015,1.0,,,,false,,GET,x,HTTP/1.1,measure,,429"                    # niepoprawna: poza RPS
} | gzip > "$TMP/a2_points.csv.gz"
printf 'ts,cpu_perc,mem_used,mem_limit\n2001.5,90.00%%,1MiB,2GiB\n2012.0,40.00%%,1MiB,2GiB\n2018.0,60.00%%,1MiB,2GiB\n2025.0,95.00%%,1MiB,2GiB\n' > "$TMP/a2_resources.csv"
cpr() { "$PY" -c "import sys; sys.path.insert(0, '$ROOT/analysis'); import load
p = load.load_points('$TMP/a2_points.csv.gz'); m = {'series': 'seria_a', 'tag': 'O1', 'params': {'WARMUP': '10s', 'DURATION': '10s'}}
r = load.cpu_per_request(p, m, '$TMP/a2_resources.csv'); print(f\"{r['measure_cpu']:g} {r['measure_rps_ok']:g} {r['cpu_ms_per_req']:g}\")"; }
check "cpu_per_request: CPU 50% w oknie pomiaru, 5 poprawnych RPS -> 100 ms rdzenia na żądanie" "50 5 100" "$(cpr)"

# saturation_point: sat_rps = zdrowa przepustowość (max RPS przed 3 kolejnymi złymi oknami), first_bad_rps = dawna miara
sp() { "$PY" -c "import sys; sys.path.insert(0, '$ROOT/analysis'); import numpy as np, pandas as pd; from saturation import saturation_point
rps = [100, 200, 300, 400, 500, 600, 700, 450, 500, 650, 700]
p50 = $1
g = pd.DataFrame({'rps': rps, 'ok_frac': 1.0, 'p50': p50})
r = saturation_point(g); f = lambda v: 'nan' if np.isnan(v) else f'{v:g}'
print(r['i'], f(r['sat_rps']), f(r['first_bad_rps']), f(r['max_healthy_rps']))"; }
check "saturation_point: spadek RPS w pierwszym złym oknie (TLS): sat = 700 (zdrowe), first_bad = 450" "7 700 450 700" \
  "$(sp "[1, 1, 1, 1, 1, 1, 1, 60, 200, 200, 200]")"
check "saturation_point: pojedyncze złe okno (5) to nie początek nasycenia; początek = 8, sat = 700" "8 700 500 700" \
  "$(sp "[1, 1, 1, 1, 1, 60, 1, 1, 200, 200, 200]")"
check "saturation_point: brak nasycenia: sat NaN, max_healthy = szczyt" "None nan nan 700" "$(sp "[1] * 11")"
exit $fail
