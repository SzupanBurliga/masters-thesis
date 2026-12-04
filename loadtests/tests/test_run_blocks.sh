#!/usr/bin/env bash
# Test run_blocks.sh z zastępczym run_experiment.sh (bez k6, dockera i ssh), w kopii w katalogu tymczasowym
# (prawdziwe results/blocks_logs zostają nietknięte). Sprawdza:
#  - bramkę po gcp_smoke: kod 4, gdy którykolwiek przebieg ma BŁĄD albo nie ma _meta.json z k6_exit 0
#    (smoke GCP 2 XII 2026: 5/5 przebiegów z kodem 128 i bez _meta.json, a bramka CPU zgłosiła OK);
#  - kod 1 po bloku z nieudanym przebiegiem (inne bloki);
#  - wznawianie: przebieg bez _meta.json (albo z k6_exit != 0) jest wykonywany od nowa, gotowy jest pomijany;
#  - APP_CPUS: bramka CPU aplikacji po gcp_smoke; gotowe przebiegi z innym APP_CPUS zatrzymują blok (kod 3).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/loadtests/lib"
cp "$ROOT/loadtests/run_blocks.sh" "$TMP/loadtests/"
cp "$ROOT/loadtests/lib/runlib.sh" "$TMP/loadtests/lib/"
cp "$ROOT/loadtests/rates.env" "$TMP/loadtests/"

# Zastępczy run_experiment.sh: argumenty jak oryginał; FAKE=ok|fail128|silent|k6fail|hot|wrongcpu|old, FAKE_ONLY=<fragment nazwy>
# ogranicza awarię do pasujących przebiegów (pozostałe ok). Każde wywołanie dopisuje nazwę do calls.txt.
cat > "$TMP/fake_run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
e=$1 s=$2 i=$3 o=$4 c=$5 r=$6
out="results/$e/$s/${i}_${TAG:-$o}_${c}_${r}"; mkdir -p "$(dirname "$out")"
echo "$out" >> calls.txt
mode=${FAKE:-ok}; [ -n "${FAKE_ONLY:-}" ] && [[ "$out" != *"$FAKE_ONLY"* ]] && mode=ok
n=${APP_CPUS:-2}; gmp=$n; [ "$mode" = wrongcpu ] && gmp=2   # jak Go bez jawnego GOMAXPROCS przy 1 CPU
meta() { echo "{\"k6_exit\":$1,\"gen_cpu_busy_p90\":$2,\"gen_cpu_busy_max\":$2,\"app_cpus\":$n,\"app_nano_cpus\":$((n * 1000000000)),\"app_gomaxprocs\":$gmp}" > "${out}_meta.json"; }
echo '{}' > "$out.json"
case $mode in
  ok|wrongcpu) meta 0 10 ;;
  old) echo '{"k6_exit":0,"gen_cpu_busy_p90":10,"gen_cpu_busy_max":10}' > "${out}_meta.json" ;;  # sprzed APP_CPUS
  hot) meta 0 75 ;;
  fail128) exit 128 ;;               # jak 2 XII: k6 zapisał wyniki, skrypt padł przed _meta.json
  silent) exit 0 ;;                  # kod 0, ale bez _meta.json
  k6fail) meta 99 10; exit 99 ;;     # k6 z kodem != 0 (meta zapisane z k6_exit 99)
esac
EOF
chmod +x "$TMP/fake_run.sh"

fail=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "BŁĄD  $1: oczekiwano [$2], jest [$3]"; fail=1; fi; }
# run <blok> [ZMIENNA=wartość ...]: uruchamia run_blocks.sh, zwraca kod; wyjście w out.txt, wywołania w calls.txt
run() {
  local b=$1; shift
  (cd "$TMP" && : > calls.txt && env RUN_EXPERIMENT="$TMP/fake_run.sh" GCP_ENV=t "$@" \
    loadtests/run_blocks.sh --pause 0 --no-check "$b" > out.txt 2>&1)
}
calls() { wc -l < "$TMP/calls.txt" | tr -d ' '; }
log_has() { grep -q "$1" "$TMP/out.txt" && echo tak || echo nie; }
clean() { rm -rf "$TMP/results"; }

# --- bramka gcp_smoke (6 przebiegów; 2 XII było ich 5)
clean; run gcp_smoke FAKE=ok; rc=$?
check "gcp_smoke, wszystko OK: kod 0" 0 $rc
check "gcp_smoke, wszystko OK: bramka smoke OK" tak "$(log_has 'bramka smoke: OK')"
check "gcp_smoke, wszystko OK: bramka CPU OK" tak "$(log_has 'bramka CPU generatora: OK')"

clean; run gcp_smoke FAKE=fail128; rc=$?
check "gcp_smoke, 5x kod 128 bez _meta.json (2 XII): kod 4" 4 $rc
check "gcp_smoke, 5x kod 128: komunikat bramki" tak "$(log_has 'bramka smoke: NIE')"
check "gcp_smoke, 5x kod 128: bramka CPU nie zgłasza OK" nie "$(log_has 'bramka CPU generatora: OK')"

clean; run gcp_smoke FAKE=fail128 FAKE_ONLY=rest_O1gen_C2; rc=$?
check "gcp_smoke, 1 przebieg z kodem 128: kod 4" 4 $rc
check "gcp_smoke, 1 przebieg z kodem 128: nazwany w logu" tak "$(log_has 'nieudany: t_smoke/seria_a/rest_O1gen_C2_1')"

clean; run gcp_smoke FAKE=silent FAKE_ONLY=grpc_O1_C5; rc=$?
check "gcp_smoke, kod 0 bez _meta.json: kod 4" 4 $rc
check "gcp_smoke, kod 0 bez _meta.json: nazwany w logu" tak "$(log_has 'brak _meta.json z k6_exit 0: t_smoke/seria_a/grpc_O1_C5_1')"

clean; run gcp_smoke FAKE=hot; rc=$?
check "gcp_smoke, CPU generatora p90 75%: kod 4" 4 $rc
check "gcp_smoke, CPU generatora p90 75%: komunikat" tak "$(log_has 'bramka CPU generatora: NIE')"

# po nieudanej bramce kolejne bloki nie startują
clean; (cd "$TMP" && : > calls.txt && env RUN_EXPERIMENT="$TMP/fake_run.sh" GCP_ENV=t FAKE=fail128 FAKE_ONLY=grpc_O1_C5 \
  loadtests/run_blocks.sh --pause 0 --no-check gcp_smoke smoke > out.txt 2>&1); rc=$?
check "gcp_smoke + smoke, bramka NIE: kod 4" 4 $rc
check "gcp_smoke + smoke, bramka NIE: blok smoke nie uruchomiony" 0 "$(grep -c blocks_smoke "$TMP/calls.txt")"

# --- inne bloki: kod 1, ale wszystkie przebiegi wykonane
clean; run smoke FAKE=fail128 FAKE_ONLY=rest_O1_C0; rc=$?
check "smoke, 1 z 2 przebiegów z błędem: kod 1" 1 $rc
check "smoke, 1 z 2 przebiegów z błędem: oba wykonane" 2 "$(calls)"
clean; run smoke FAKE=ok; rc=$?
check "smoke, wszystko OK: kod 0" 0 $rc

# --- wznawianie
clean; run gcp_smoke FAKE=fail128 >/dev/null; run gcp_smoke FAKE=ok; rc=$?
check "wznowienie po 6x kod 128 (pliki .json bez _meta.json): wszystkie 6 od nowa" 6 "$(calls)"
check "wznowienie po 5x kod 128: kod 0" 0 $rc
run gcp_smoke FAKE=ok
check "kolejne wznowienie: gotowe pominięte (0 wywołań)" 0 "$(calls)"
clean; run smoke FAKE=k6fail FAKE_ONLY=grpc_O1_C5 >/dev/null; run smoke FAKE=ok
check "wznowienie po k6_exit 99 w _meta.json: tylko ten przebieg od nowa" "1 grpc_O1_C5_1" "$(calls) $(basename "$(cat "$TMP/calls.txt")")"
clean; run gcp_smoke FAKE=fail128 >/dev/null
(cd "$TMP" && env RUN_EXPERIMENT="$TMP/fake_run.sh" GCP_ENV=t loadtests/run_blocks.sh --dry-run gcp_smoke > out.txt 2>&1)
check "--dry-run po 6x kod 128: do zrobienia 6" tak "$(log_has 'do zrobienia 6')"

# --- APP_CPUS (aplikacja 1 CPU na GCP)
clean; run gcp_smoke FAKE=ok APP_CPUS=1; rc=$?
check "gcp_smoke, APP_CPUS=1: kod 0" 0 $rc
check "gcp_smoke, APP_CPUS=1: bramka CPU aplikacji OK" tak "$(log_has 'bramka CPU aplikacji: OK (1 CPU, GOMAXPROCS 1)')"
clean; run gcp_smoke FAKE=wrongcpu FAKE_ONLY=graphql APP_CPUS=1; rc=$?
check "gcp_smoke, APP_CPUS=1, GOMAXPROCS 2 w jednym przebiegu: kod 4" 4 $rc
check "gcp_smoke, GOMAXPROCS 2: komunikat" tak "$(log_has 'bramka CPU aplikacji: NIE')"
clean; run gcp_smoke FAKE=ok >/dev/null; run gcp_smoke FAKE=ok APP_CPUS=1; rc=$?
check "gotowe przebiegi z 2 CPU, teraz APP_CPUS=1: kod 3" 3 $rc
check "gotowe przebiegi z 2 CPU, teraz APP_CPUS=1: nic nie uruchomione" 0 "$(calls)"
check "gotowe przebiegi z 2 CPU, teraz APP_CPUS=1: komunikat" tak "$(log_has 'inny limit CPU aplikacji niż APP_CPUS=1')"
clean; run gcp_smoke FAKE=old >/dev/null; run gcp_smoke FAKE=ok APP_CPUS=1; rc=$?
check "_meta.json sprzed APP_CPUS (= 2 CPU), teraz APP_CPUS=1: kod 3" 3 $rc
run gcp_smoke FAKE=ok; rc=$?
check "gcp_smoke z _meta.json sprzed APP_CPUS (bez app_*), APP_CPUS domyślnie: bramka CPU aplikacji NIE, kod 4" "4 0" "$rc $(calls)"
clean; run smoke FAKE=old >/dev/null; run smoke FAKE=ok; rc=$?
check "smoke z _meta.json sprzed APP_CPUS, APP_CPUS domyślnie (2): gotowe, 0 wywołań, kod 0" "0 0" "$rc $(calls)"

# --- sufit rampy A1 O3 na GCP (6000 RPS w 9 min, tempo jak O1: 12000/18 min) i jego pokrycie w gcp_smoke
# (OVERHEAD_S=45 jak w remote_run.sh)
(cd "$TMP" && env RUN_EXPERIMENT="$TMP/fake_run.sh" GCP_ENV=t OVERHEAD_S=45 loadtests/run_blocks.sh --dry-run gcp_a1 > out.txt 2>&1)
check "gcp_a1 --dry-run: 24 przebiegi" tak "$(log_has 'blok gcp_a1: 24 przebiegów')"
check "gcp_a1: przebieg O3 szacowany na 9 min + narzut (585 s)" tak "$(grep -q 'rest_O3_ramp_C0_1 *585s' "$TMP/out.txt" && echo tak || echo nie)"
check "gcp_a1: przebieg O1 szacowany na 18 min + narzut (1125 s)" tak "$(grep -q 'graphql_O1_ramp_C0_1 *1125s' "$TMP/out.txt" && echo tak || echo nie)"
check "gcp_a1: REST O1 szacowany na 27 min + narzut (1665 s)" tak "$(grep -q 'rest_O1_ramp_C0_1 *1665s' "$TMP/out.txt" && echo tak || echo nie)"
cat > "$TMP/argv_run.sh" <<'EOF2'
#!/usr/bin/env bash
out="results/$1/$2/${3}_${TAG:-$4}_${5}_${6}"; mkdir -p "$(dirname "$out")"
echo "$3 $4 $5 rate=$7 MAXRATE=${MAXRATE:-} RAMP=${RAMP:-} FRAC=${LOAD_FRAC:-} ATK=${ATTACK_RATE:-} LR=${LEGIT_RATE:-} LOP=${LEGIT_OP:-} LO=${LEGIT_ONLY:-} AD=${ATTACK_DUR:-} RC=${RECOVER:-} -> $out" >> calls.txt
echo "{\"k6_exit\":0,\"gen_cpu_busy_p90\":10,\"app_cpus\":${APP_CPUS:-2},\"app_nano_cpus\":$(( ${APP_CPUS:-2} * 1000000000 )),\"app_gomaxprocs\":${APP_CPUS:-2},\"params\":{\"MAXRATE\":\"${MAXRATE:-}\",\"RAMP\":\"${RAMP:-}\",\"LOAD_FRAC\":\"${LOAD_FRAC:-}\"}}" > "${out}_meta.json"
for x in .json _points.csv.gz _k6.log; do echo x > "${out}$x"; done
EOF2
chmod +x "$TMP/argv_run.sh"
argv_keep() { (cd "$TMP" && : > calls.txt && env RUN_EXPERIMENT="$TMP/argv_run.sh" GCP_ENV=t "${@:2}" \
  loadtests/run_blocks.sh --pause 0 --no-check "$1" > out.txt 2>&1); }  # jak argv, ale bez czyszczenia results/
argv() { (cd "$TMP" && rm -rf results && : > calls.txt && env RUN_EXPERIMENT="$TMP/argv_run.sh" GCP_ENV=t "${@:2}" \
  loadtests/run_blocks.sh --pause 0 --no-check "$1" > out.txt 2>&1); }
argv gcp_a1
check "gcp_a1: O3 do 6000 RPS w 9m" 12 "$(grep -c ' O3 .*MAXRATE=6000 RAMP=9m' "$TMP/calls.txt")"
check "gcp_a1: GraphQL/gRPC O1 do 12000 RPS w 18m" 8 "$(grep -c '^g[a-z]* O1 .*MAXRATE=12000 RAMP=18m' "$TMP/calls.txt")"
check "gcp_a1: REST O1 do 18000 RPS w 27m (A1_REST_O1_MAX)" 4 "$(grep -c '^rest O1 .*MAXRATE=18000 RAMP=27m' "$TMP/calls.txt")"
check "gcp_a1: domyślnie C0 i C2" "12 12 0" "$(grep -c ' C0 rate' "$TMP/calls.txt") $(grep -c ' C2 rate' "$TMP/calls.txt") $(grep -c ' C5 rate' "$TMP/calls.txt")"
argv gcp_a1 A1_CFGS=C5
check "gcp_a1 A1_CFGS=C5: 12 ramp, same C5" "12 12" "$(calls) $(grep -c ' C5 rate' "$TMP/calls.txt")"
check "gcp_a1 A1_CFGS=C5: sufity jak C0/C2 (REST O1 18000/27m, O1 12000/18m, O3 6000/9m)" "2 4 6" \
  "$(grep -c '^rest O1 C5 .*MAXRATE=18000 RAMP=27m' "$TMP/calls.txt") $(grep -c '^g[a-z]* O1 C5 .*MAXRATE=12000 RAMP=18m' "$TMP/calls.txt") $(grep -c ' O3 C5 .*MAXRATE=6000 RAMP=9m' "$TMP/calls.txt")"
argv gcp_a1 A1_CFGS=C7; rc=$?
check "gcp_a1 A1_CFGS=C7: zła definicja (kod 2)" 2 $rc
argv gcp_a1 A1_O3_MAX=5000 A1_O3_RAMP=8m
check "gcp_a1: --set A1_O3_MAX/A1_O3_RAMP działa" 12 "$(grep -c ' O3 .*MAXRATE=5000 RAMP=8m' "$TMP/calls.txt")"
# bramka CPU generatora przy realnym tempie: 50% SAT (rates.env: REST O1 7000, gRPC O3 1530, REST O3 2230) z TLS
argv gcp_smoke
check "gcp_smoke: REST O1 C2 przy 50% SAT (3500)" 1 "$(grep -c '^rest O1 C2 rate=3500 ' "$TMP/calls.txt")"
check "gcp_smoke: gRPC O3 C2 przy 50% SAT (765)" 1 "$(grep -c '^grpc O3 C2 rate=765 ' "$TMP/calls.txt")"
check "gcp_smoke: bez REST O1 C0 przy suficie" 0 "$(grep -c '^rest O1 C0 ' "$TMP/calls.txt")"
check "gcp_smoke: B w C5 przez gRPC, napastnik 6000/s, legalni 30% SAT_GRPC_O3 (459)" 1 "$(grep -c '^grpc O3 C5 rate=459 .*ATK=6000 LR=459 LOP=O3' "$TMP/calls.txt")"
argv gcp_smoke GEN_B_IFACE=rest
check "gcp_smoke GEN_B_IFACE=rest: legalni 30% SAT_REST_O3 (669)" 1 "$(grep -c '^rest O3 C5 rate=669 .*ATK=6000 LR=669 LOP=O3' "$TMP/calls.txt")"
argv gcp_smoke GEN_B_IFACE=soap; rc=$?
check "gcp_smoke GEN_B_IFACE=soap: zła definicja (kod 2)" 2 $rc
argv gcp_smoke A2_FRAC=0.7
check "gcp_smoke: tempo idzie za A2_FRAC (70% z 7000 = 4900)" 1 "$(grep -c '^rest O1 C2 rate=4900 ' "$TMP/calls.txt")"
argv gcp_smoke GEN_TEST_RATE_O3=7000 ATTACK_RATE_B=3000
check "gcp_smoke: GEN_TEST_RATE_O3 i ATTACK_RATE_B" "1 1" "$(grep -c '^grpc O3 C2 rate=7000 ' "$TMP/calls.txt") $(grep -c 'ATK=3000 ' "$TMP/calls.txt")"
grep -v '^SAT_' "$TMP/loadtests/rates.env" > "$TMP/loadtests/rates_nosat.env"
argv gcp_smoke RATES=loadtests/rates_nosat.env A1_O3_MAX=7000
check "gcp_smoke bez SAT (przed A1): sufity ramp (12000, A1_O3_MAX)" "1 1" "$(grep -c '^rest O1 C2 rate=12000 ' "$TMP/calls.txt") $(grep -c '^grpc O3 C2 rate=7000 ' "$TMP/calls.txt")"

# --- A2: frakcja SAT (A2_FRAC, domyślnie 0.5) w tempie i w _meta.json; gotowe z inną frakcją = stop (kod 3)
argv gcp_a2 A2_CFGS=C0 A2_REPS=1
check "gcp_a2: 6 przebiegów, 50% SAT (REST O1 3500, GraphQL O3 535)" "6 1 1" \
  "$(calls) $(grep -c '^rest O1 C0 rate=3500 .*FRAC=0.5' "$TMP/calls.txt") $(grep -c '^graphql O3 C0 rate=535 ' "$TMP/calls.txt")"
check "gcp_a2: LOAD_FRAC w _meta.json" 6 "$(cat "$TMP"/results/t/seria_a/*_meta.json | grep -c '"LOAD_FRAC":"0.5"')"
argv_keep gcp_a2 A2_CFGS=C0 A2_REPS=1; rc=$?
check "gcp_a2 powtórzone: gotowe pominięte" "0 0" "$rc $(calls)"
argv_keep gcp_a2 A2_CFGS=C0 A2_REPS=1 A2_FRAC=0.7; rc=$?
check "gcp_a2 A2_FRAC=0.7 na gotowych z 0.5: kod 3, nic nie uruchomione" "3 0" "$rc $(calls)"
check "gcp_a2 inna frakcja: komunikat" tak "$(log_has 'inną frakcję SAT')"
argv gcp_a2 A2_CFGS=C0 A2_REPS=1 A2_FRAC=0.7
check "gcp_a2 A2_FRAC=0.7: 70% SAT (REST O1 4900)" 1 "$(grep -c '^rest O1 C0 rate=4900 .*FRAC=0.7' "$TMP/calls.txt")"
argv gcp_a2 A2_CFGS=C0 A2_REPS=1 A2_FRAC=50; rc=$?
check "gcp_a2 A2_FRAC=50: zła definicja (kod 2)" 2 $rc

# --- seria B "ten sam napastnik": stałe tempo ataku O3, legalni 30% SAT danego interfejsu
argv gcp_b
check "gcp_b: 27 przebiegów (3 powt. x 3 interfejsy x C0/C4/C5), napastnik 6000/s" "27 27" "$(calls) $(grep -c ' O3 C[045] .*ATK=6000 ' "$TMP/calls.txt")"
check "gcp_b: legalni 30% SAT O3 (REST 669, GraphQL 321, gRPC 459)" "9 9 9" \
  "$(grep -c '^rest .*LR=669 LOP=O3' "$TMP/calls.txt") $(grep -c '^graphql .*LR=321 LOP=O3' "$TMP/calls.txt") $(grep -c '^grpc .*LR=459 LOP=O3' "$TMP/calls.txt")"
check "gcp_b: oś 120/300/180 s, katalog seria_b" "27 27" "$(grep -c 'LO=120 AD=300 RC=180' "$TMP/calls.txt") $(grep -c -- '-> results/t/seria_b/[a-z]*_O3_atk6000_C[045]_[123]$' "$TMP/calls.txt")"
argv gcp_b B_ATTACK_RATES="6000 3000" B_LEGIT_OP=O1
check "gcp_b: drugi poziom 3000/s i legalni O1 (REST 30% z 7000 = 2100)" "54 27 18" \
  "$(calls) $(grep -c 'ATK=3000 ' "$TMP/calls.txt") $(grep -c '^rest .*LR=2100 LOP=O1' "$TMP/calls.txt")"
argv gcp_b_mini
check "gcp_b_mini: 9 przebiegów, 1 powt., oś 60/120/90 s, osobny katalog t_bmini" "9 9 9" \
  "$(calls) $(grep -c 'LO=60 AD=120 RC=90' "$TMP/calls.txt") $(grep -c -- '-> results/t_bmini/seria_b/.*_1$' "$TMP/calls.txt")"
argv gcp_b RATES=loadtests/rates_nosat.env; rc=$?
check "gcp_b bez SAT: zła definicja (kod 2)" 2 $rc

# --- wznowienie po wywłaszczeniu spot (ta sama komenda): przerwany przebieg (pliki bez _meta.json) od nowa, gotowe pominięte
resume() { # resume <opis> <plik przerwanego przebiegu bez rozszerzenia, względem results/> <blok> [ZMIENNA=wartość ...]
  local d=$1 f=$2; shift 2
  argv "$@"; local n; n=$(calls)
  rm -f "$TMP/results/${f}_meta.json"
  argv_keep "$@"; local rc=$?
  check "wznowienie $d: kod 0, 1 z $n przebiegów od nowa (przerwany)" "0 1 1" \
    "$rc $(calls) $(grep -c -- "-> results/${f}\$" "$TMP/calls.txt")"
}
resume "rampy C5" t/seria_a/grpc_O3_ramp_C5_2 gcp_a1 A1_CFGS=C5
resume "A2 50% (A2_ONLY_REPS)" t/seria_a/rest_O1_C3_2 gcp_a2 A2_CFGS="C0 C3" A2_REPS=2 A2_ONLY_REPS=2
resume "mini-B" t_bmini/seria_b/graphql_O3_atk6000_C4_1 gcp_b_mini

# --- dogrywka REST O1 z sufitem 18000 (A1_IFACES, A1_OPS); stare rampy z sufitem 12000 do seria_a/ceiling12k/
D=(A1_IFACES=rest A1_OPS=O1)                  # REST O1 domyślnie 18000 w 27m (A1_REST_O1_MAX/RAMP)
OLD=(A1_REST_O1_MAX=12000 A1_REST_O1_RAMP=18m)
argv gcp_a1 "${D[@]}"
check "dogrywka: 4 przebiegi, wszystkie rest O1 do 18000 w 27m" "4 4" "$(calls) $(grep -c '^rest O1 C[02] .*MAXRATE=18000 RAMP=27m' "$TMP/calls.txt")"
argv gcp_a1 "${OLD[@]}"                       # pełne A1 z sufitem REST O1 12000 (24 gotowe)
(cd "$TMP" && env RUN_EXPERIMENT="$TMP/argv_run.sh" GCP_ENV=t OVERHEAD_S=45 "${D[@]}" loadtests/run_blocks.sh --dry-run gcp_a1 > out.txt 2>&1)
check "dogrywka --dry-run: do zrobienia 4 (stare z sufitem 12000 nie są gotowe)" tak "$(log_has 'blok gcp_a1: 4 przebiegów, do zrobienia 4')"
check "dogrywka --dry-run: 4 do przeniesienia, nic nie przeniesione" "4 nie" \
  "$(grep -c 'inny sufit niż 18000' "$TMP/out.txt") $([ -d "$TMP/results/t/seria_a/ceiling12k" ] && echo tak || echo nie)"
check "dogrywka --dry-run: szacunek 27 min + narzut (1665 s)" tak "$(grep -q 'rest_O1_ramp_C0_1 *1665s' "$TMP/out.txt" && echo tak || echo nie)"
argv_keep gcp_a1 "${D[@]}"; rc=$?
check "dogrywka: kod 0, wykonane 4" "0 4" "$rc $(calls)"
check "dogrywka: stare rampy w ceiling12k (4 x _meta, .json, punkty, k6.log)" 16 "$(ls "$TMP/results/t/seria_a/ceiling12k" | wc -l)"
check "dogrywka: w ceiling12k sufit 12000" 4 "$(cat "$TMP"/results/t/seria_a/ceiling12k/*_meta.json | grep -c '"MAXRATE":"12000"')"
check "dogrywka: w katalogu serii rest O1 z sufitem 18000" 4 "$(cat "$TMP"/results/t/seria_a/rest_O1_ramp_*_meta.json | grep -c '"MAXRATE":"18000"')"
check "dogrywka: pozostałe 20 przebiegów nietknięte" 20 "$(ls "$TMP"/results/t/seria_a/*_meta.json | grep -vc rest_O1_ramp)"
check "dogrywka: przeniesienie w logu bloku" 4 "$(grep -c 'sufit 12000: .*ceiling12k' "$TMP/results/blocks_logs/gcp_a1.log")"
argv_keep gcp_a1 "${D[@]}"
check "dogrywka powtórzona: gotowe pominięte (0 wywołań)" 0 "$(calls)"
argv_keep gcp_a1 "${D[@]}" "${OLD[@]}"                # sufit 12000 znowu: nowe 18000 do ceiling18k
check "powrót do sufitu 12000: 4 wywołania, ceiling18k z 4 przebiegami" "4 4" "$(calls) $(ls "$TMP"/results/t/seria_a/ceiling18k/*_meta.json | wc -l)"
argv_keep gcp_a1 "${D[@]}"; rc=$?                      # ceiling12k ma już te nazwy: nie nadpisuje, kod 3
check "ceiling12k zajęty: kod 3, nic nie uruchomione" "3 0" "$rc $(calls)"

exit $fail
