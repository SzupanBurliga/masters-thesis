#!/usr/bin/env bash
# Wspólne funkcje orkiestracji (source z run_matrix.sh, run_blocks.sh i run_experiment.sh): odkładanie zakłóconych
# przebiegów, wersja kodu do _meta.json.
# Przebieg zakłócony (analysis/check_run.py, kod 4) trafia do <seria>/disturbed/ z dopiskiem _tryN, a skrypt wywołujący
# powtarza go najwyżej MAX_RETRY razy. Kryteria: osiągnięty RPS < 95% zadanego lub skok p95 w serii A ze stałym ruchem
# w konfiguracjach DIST_CONFIGS (domyślnie C0) oraz przerwa w próbkach docker stats > 10 s w każdej serii.
MAX_RETRY=${MAX_RETRY:-2}
PY=${PY:-$HOME/venv-thesis/bin/python}
RUN_SUFFIXES=(.json _meta.json _points.csv.gz _k6.log _resources.csv _pg_resources.csv _hostcpu.txt _gencpu.txt _seed.txt _check.json _pg.log)

park_run() { # park_run <wynik_bez_rozszerzenia> <nr_próby>: przenosi pliki przebiegu do disturbed/
  local f=$1 n=$2 d; d="$(dirname "$f")/disturbed"; mkdir -p "$d"
  for x in "${RUN_SUFFIXES[@]}"; do [ -e "${f}${x}" ] && mv "${f}${x}" "${d}/$(basename "$f")_try${n}${x}"; done
  return 0
}

done_run() { # done_run <wynik_bez_rozszerzenia>: 0 = przebieg gotowy (_meta.json z k6_exit 0), inaczej do zrobienia od nowa.
  # Sam .json / _points.csv.gz nie wystarcza: k6 zapisuje je także po przerwaniu, a run_experiment.sh mógł paść po k6
  # (np. kod 128 przed _meta.json, smoke GCP 2 XII 2026). Wspólne dla run_blocks.sh, run_matrix.sh, run_a1_calibration.sh.
  grep -qs '"k6_exit":0[,}]' "$1_meta.json"
}

check_disturbed() { # check_disturbed <wynik>: 0 = w porządku / nie dotyczy, 4 = zakłócony, 5 = brak Pythona, inne = błąd
  if [ ! -x "$PY" ]; then echo "UWAGA: brak $PY — pomijam sprawdzenie zakłóceń $1" >&2; return 5; fi
  "$PY" analysis/check_run.py "$1"
}

bench_commit() { # ustawia COMMIT i DIRTY: z git, a w kopii bez .git (maszyny GCP) z .bench_commit (gcp_run.sh)
  # Bez .git `git status` zwraca 128, a przy set -e + pipefail przerywało to run_experiment.sh przed zapisem
  # _meta.json (smoke GCP 2 XII 2026). Działa przy set -euo pipefail w każdym przypadku; test: loadtests/tests/test_runlib.sh
  if git rev-parse HEAD >/dev/null 2>&1; then
    COMMIT=$(git rev-parse HEAD); DIRTY=$(git status --porcelain | wc -l)
  else
    COMMIT=$(sed -n 1p .bench_commit 2>/dev/null || true); DIRTY=$(sed -n 2p .bench_commit 2>/dev/null || true)
    COMMIT=${COMMIT:-none}; DIRTY=${DIRTY:-unknown}
  fi
}
