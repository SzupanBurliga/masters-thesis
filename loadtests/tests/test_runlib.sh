#!/usr/bin/env bash
# Testy funkcji z loadtests/lib/runlib.sh. Uruchamiane przez loadtests/tests/run.sh (make test).
# bench_commit: kopia repozytorium na maszynach GCP nie ma .git; wcześniej `git status` zwracał tam 128 i przy
# set -euo pipefail run_experiment.sh kończył się przed zapisem _meta.json (smoke GCP 2 XII 2026).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LIB="$ROOT/loadtests/lib/runlib.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# git nie może znaleźć repozytorium powyżej katalogu testowego (np. gdy TMPDIR leży w repozytorium)
export GIT_CEILING_DIRECTORIES=$TMP
fail=0

check() { # check <opis> <oczekiwany wynik> <faktyczny wynik>
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "BŁĄD  $1: oczekiwano [$2], jest [$3]"; fail=1; fi
}
run_bc() { # run_bc <katalog>: bench_commit w trybie run_experiment.sh (set -euo pipefail); wypisuje "kod COMMIT DIRTY"
  (cd "$1" && bash -c "set -euo pipefail; source '$LIB'; bench_commit; echo \"\$COMMIT \$DIRTY\"" 2>&1; echo "kod=$?") | tr '\n' ' ' | sed 's/ $//'
}

# 1. bez .git, z .bench_commit (jak po gcp_run.sh)
mkdir "$TMP/z_bench"; printf 'abc123\n3\n' > "$TMP/z_bench/.bench_commit"
check "bez .git, z .bench_commit" "abc123 3 kod=0" "$(run_bc "$TMP/z_bench")"

# 2. bez .git i bez .bench_commit
mkdir "$TMP/pusty"
check "bez .git, bez .bench_commit" "none unknown kod=0" "$(run_bc "$TMP/pusty")"

# 3. pusty .bench_commit
mkdir "$TMP/pusty_bench"; : > "$TMP/pusty_bench/.bench_commit"
check "bez .git, pusty .bench_commit" "none unknown kod=0" "$(run_bc "$TMP/pusty_bench")"

# 4. repozytorium git: commit z git, DIRTY = liczba zmian (1 plik nieśledzony)
mkdir "$TMP/repo"
(cd "$TMP/repo" && git init -q && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init && touch nowy)
sha=$(git -C "$TMP/repo" rev-parse HEAD)
check "repozytorium git" "$sha 1 kod=0" "$(run_bc "$TMP/repo")"

# 5. repozytorium git bez commitów (rev-parse HEAD zawodzi): jak brak .git, bez przerwania skryptu
mkdir "$TMP/repo0"; (cd "$TMP/repo0" && git init -q)
check "repozytorium git bez commitów" "none unknown kod=0" "$(run_bc "$TMP/repo0")"

# done_run: gotowy wyłącznie przy _meta.json z k6_exit 0 (wznawianie w run_blocks.sh, run_matrix.sh, run_a1_calibration.sh)
dr() { (cd "$TMP/dr" && bash -c "source '$LIB'; done_run '$1'" && echo gotowy || echo do_zrobienia); }
mkdir "$TMP/dr"; cd "$TMP/dr" || exit 1
echo '{}' > bez_meta.json; echo x > bez_meta_points.csv.gz                   # jak po kodzie 128: wyniki k6 bez _meta.json
echo '{"rep":1,"k6_exit":0,"oom_killed":"false"}' > ok_meta.json
echo '{"rep":1,"k6_exit":99,"oom_killed":"false"}' > k6fail_meta.json
echo '{"rep":1,"k6_exit":0}' > ok_koniec_meta.json
: > pusty_meta.json
cd - >/dev/null || exit 1
check "done_run: .json i punkty bez _meta.json" do_zrobienia "$(dr bez_meta)"
check "done_run: _meta.json z k6_exit 0" gotowy "$(dr ok)"
check "done_run: _meta.json z k6_exit 0 na końcu obiektu" gotowy "$(dr ok_koniec)"
check "done_run: _meta.json z k6_exit 99" do_zrobienia "$(dr k6fail)"
check "done_run: pusty _meta.json" do_zrobienia "$(dr pusty)"
check "done_run: brak jakichkolwiek plików" do_zrobienia "$(dr nie_ma)"

# cpu_conflict: gotowy przebieg z innym limitem CPU aplikacji niż APP_CPUS (brak app_cpus = 2)
cc() { (cd "$TMP/dr" && APP_CPUS=$2 bash -c "source '$LIB'; cpu_conflict '$1'" && echo konflikt || echo brak); }
echo '{"k6_exit":0,"app_cpus":1}' > "$TMP/dr/c1_meta.json"
echo '{"k6_exit":99,"app_cpus":1}' > "$TMP/dr/c1fail_meta.json"
check "cpu_conflict: app_cpus 1, APP_CPUS=1" brak "$(cc c1 1)"
check "cpu_conflict: app_cpus 1, APP_CPUS=2" konflikt "$(cc c1 2)"
check "cpu_conflict: brak app_cpus (stary = 2), APP_CPUS=1" konflikt "$(cc ok 1)"
check "cpu_conflict: brak app_cpus (stary = 2), APP_CPUS=2" brak "$(cc ok 2)"
check "cpu_conflict: brak app_cpus, APP_CPUS nieustawione (2)" brak "$(cc ok '')"
check "cpu_conflict: k6_exit 99 (do powtórki, nie konflikt)" brak "$(cc c1fail 2)"
check "cpu_conflict: bez _meta.json" brak "$(cc bez_meta 1)"

exit $fail
