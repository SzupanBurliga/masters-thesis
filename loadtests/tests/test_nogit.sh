#!/usr/bin/env bash
# Skrypty uruchamiane na maszynach GCP działają w kopii repozytorium bez .git (gcp_run.sh synchronizuje pliki tarem).
# Jedyne dozwolone wywołanie git to bench_commit w lib/runlib.sh (z obsługą braku .git); każde inne miejsce ma z niego
# korzystać. Komentarze są pomijane.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
SCRIPTS=(loadtests/run_experiment.sh loadtests/run_blocks.sh loadtests/run_matrix.sh loadtests/run_a1_calibration.sh
  loadtests/reset_db.sh loadtests/make_rates.sh loadtests/wait_ready.sh loadtests/check_complete.sh
  loadtests/export_resources.sh infra/gcp/remote_run.sh)
fail=0
for f in "${SCRIPTS[@]}"; do
  [ -f "$f" ] || { echo "BŁĄD  brak pliku $f"; fail=1; continue; }
  hits=$(grep -nE '(^|[^[:alnum:]_./-])git([[:space:]]|$)|\.git([^[:alnum:]_]|$)' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' | sed 's/[[:space:]]*#.*$//' \
    | grep -E '(^|[^[:alnum:]_./-])git([[:space:]]|$)|\.git([^[:alnum:]_]|$)' || true)
  if [ -n "$hits" ]; then echo "BŁĄD  $f wywołuje git bezpośrednio (użyj bench_commit z lib/runlib.sh):"; echo "$hits" | sed 's/^/        /'; fail=1
  else echo "ok    $f"; fi
done
# runlib.sh: git wyłącznie wewnątrz bench_commit
out=$(awk '/^bench_commit\(\)/{f=1} f&&/^}/{f=0; next} !f && !/^[[:space:]]*#/ && /(^|[^[:alnum:]_.\/-])git([[:space:]]|$)/' loadtests/lib/runlib.sh)
if [ -n "$out" ]; then echo "BŁĄD  loadtests/lib/runlib.sh: git poza bench_commit:"; echo "$out" | sed 's/^/        /'; fail=1
else echo "ok    loadtests/lib/runlib.sh (git tylko w bench_commit)"; fi
exit $fail
