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

# --- bramka gcp_smoke (5 przebiegów)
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
check "wznowienie po 5x kod 128 (pliki .json bez _meta.json): wszystkie 5 od nowa" 5 "$(calls)"
check "wznowienie po 5x kod 128: kod 0" 0 $rc
run gcp_smoke FAKE=ok
check "kolejne wznowienie: gotowe pominięte (0 wywołań)" 0 "$(calls)"
clean; run smoke FAKE=k6fail FAKE_ONLY=grpc_O1_C5 >/dev/null; run smoke FAKE=ok
check "wznowienie po k6_exit 99 w _meta.json: tylko ten przebieg od nowa" "1 grpc_O1_C5_1" "$(calls) $(basename "$(cat "$TMP/calls.txt")")"
clean; run gcp_smoke FAKE=fail128 >/dev/null
(cd "$TMP" && env RUN_EXPERIMENT="$TMP/fake_run.sh" GCP_ENV=t loadtests/run_blocks.sh --dry-run gcp_smoke > out.txt 2>&1)
check "--dry-run po 5x kod 128: do zrobienia 5" tak "$(log_has 'do zrobienia 5')"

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

exit $fail
