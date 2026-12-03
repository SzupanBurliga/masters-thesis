#!/usr/bin/env bash
# make_rates.sh: domyślnie brak nasycenia do sufitu rampy = kod 4 i brak pliku (A2 wstrzymane);
# --ceil-as-sat (ręcznie) = SAT = min(punkty nasycenia, sufit z params.MAXRATE), linia oznaczona komentarzem.
# Kopia skryptu w katalogu tymczasowym; analysis/saturation.py zastąpiony atrapą (podsumowania są gotowe w teście).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PYREAL=${PY:-$HOME/venv-thesis/bin/python}
[ -x "$PYREAL" ] || { echo "pominięty: brak $PYREAL (venv z pandas)"; exit 0; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/loadtests/lib" "$TMP/analysis"
cp "$ROOT/loadtests/make_rates.sh" "$TMP/loadtests/"; cp "$ROOT/loadtests/lib/runlib.sh" "$TMP/loadtests/lib/"
printf 'abc1234\n0\n' > "$TMP/.bench_commit"
echo 'print("atrapa")' > "$TMP/analysis/saturation.py"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "BŁĄD  $1: oczekiwano [$2], jest [$3]"; fail=1; fi; }

# env t: O1 nasycone wszędzie; O3: REST bez nasycenia w obu powt., gRPC w jednym, GraphQL nasycone
setup() {
  rm -rf "$TMP/results"; local d="$TMP/results/t"; mkdir -p "$d/seria_a"
  local h="iface,op,config,rep,base_p50_ms,p50_limit_ms,max_healthy_rps,sat_rps,first_bad_rps,peak_rps,min_ok_frac,host_cpu_max_pct"
  { echo "$h"
    for i in rest graphql grpc; do for r in 1 2; do echo "$i,O1,C0,$r,0.5,10,9000,900$r.0,9000,9500,1.0,50"; done; done
  } > "$d/seria_a_saturation_O1_ramp_summary.csv"
  { echo "$h"
    echo "rest,O3,C0,1,1,10,5940,,,5941,1.0,40"; echo "rest,O3,C0,2,1,10,5930,,,5936,1.0,40"
    echo "graphql,O3,C0,1,4,19,2385,2487.0,2480,2659,1.0,50"; echo "graphql,O3,C0,2,4,18,2590,2712.0,2712,2935,1.0,49"
    echo "grpc,O3,C0,1,1,10,3900,3955.0,3955,4100,1.0,42"; echo "grpc,O3,C0,2,1,10,5940,,,5940,1.0,43"
  } > "$d/seria_a_saturation_O3_ramp_summary.csv"
  for i in rest graphql grpc; do for r in 1 2; do
    echo '{"k6_exit":0,"params":{"MAXRATE":"12000"}}' > "$d/seria_a/${i}_O1_ramp_C0_${r}_meta.json"
    echo '{"k6_exit":0,"params":{"MAXRATE":"6000"}}' > "$d/seria_a/${i}_O3_ramp_C0_${r}_meta.json"
  done; done
}
mr() { (cd "$TMP" && PY="$PYREAL" loadtests/make_rates.sh "$@" > out.txt 2> err.txt); }
val() { sed -n "s/^$1=\([0-9]*\).*/\1/p" "$TMP/rates.env"; }

setup; mr t rates.env; rc=$?
check "domyślnie, brak nasycenia: kod 4" 4 $rc
check "domyślnie, brak nasycenia: plik niezapisany" nie "$([ -f "$TMP/rates.env" ] && echo tak || echo nie)"
check "domyślnie, brak nasycenia: nazwane kombinacje" "tak tak" \
  "$(grep -q 'rest O3: brak nasycenia' "$TMP/err.txt" && echo tak) $(grep -q 'grpc O3: brak nasycenia' "$TMP/err.txt" && echo tak)"

setup; mr --ceil-as-sat t rates.env; rc=$?
check "--ceil-as-sat: kod 0" 0 $rc
check "--ceil-as-sat: REST O3 = sufit 6000" 6000 "$(val SAT_REST_O3)"
check "--ceil-as-sat: gRPC O3 = min(3955, sufit) = 3950" 3950 "$(val SAT_GRPC_O3)"
check "--ceil-as-sat: GraphQL O3 bez zmian (min 2487 -> 2480)" 2480 "$(val SAT_GRAPHQL_O3)"
check "--ceil-as-sat: REST O1 bez zmian (min 9001 -> 9000)" 9000 "$(val SAT_REST_O1)"
check "--ceil-as-sat: komentarz SUFIT przy REST O3 i gRPC O3" 2 "$(grep -c '^SAT_.*SUFIT rampy (--ceil-as-sat)' "$TMP/rates.env")"
check "--ceil-as-sat: bez komentarza SUFIT przy nasyconych" 0 "$(grep -E '^SAT_(GRAPHQL_O3|REST_O1|GRPC_O1|GRAPHQL_O1)=' "$TMP/rates.env" | grep -c SUFIT)"
check "--ceil-as-sat: nagłówek z listą" tak "$(grep -q '^# UWAGA: --ceil-as-sat; .*SAT_REST_O3=6000' "$TMP/rates.env" && echo tak || echo nie)"
check "--ceil-as-sat: plik da się wczytać w bash" "6000 3950" "$(bash -c "source '$TMP/rates.env'; echo \$SAT_REST_O3 \$SAT_GRPC_O3")"

setup; rm "$TMP/results/t/seria_a/rest_O3_ramp_C0_2_meta.json"; rm -f "$TMP/rates.env"; mr --ceil-as-sat t rates.env; rc=$?
check "--ceil-as-sat bez sufitu w _meta.json: kod 4, plik niezapisany" "4 nie" "$rc $([ -f "$TMP/rates.env" ] && echo tak || echo nie)"

# wszystko nasycone: flaga nic nie zmienia (ten sam plik co bez niej)
setup; sed -i 's/^rest,O3,C0,\(.\),1,10,59[34]0,,,/rest,O3,C0,\1,1,10,4000,4100.0,4100,/; s/^grpc,O3,C0,2,1,10,5940,,,/grpc,O3,C0,2,1,10,4000,4200.0,4200,/' \
  "$TMP/results/t/seria_a_saturation_O3_ramp_summary.csv"
mr t rates.env; a=$(cat "$TMP/rates.env"); mr --ceil-as-sat t rates.env; b=$(cat "$TMP/rates.env")
check "wszystko nasycone: ten sam plik z flagą i bez" tak "$([ "$a" = "$b" ] && echo tak || echo nie)"
check "wszystko nasycone: bez komentarza SUFIT" 0 "$(grep -c SUFIT "$TMP/rates.env")"
exit $fail
