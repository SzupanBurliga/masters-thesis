#!/usr/bin/env bash
# Wspólne funkcje orkiestracji (source z run_matrix.sh i run_blocks.sh): odkładanie zakłóconych przebiegów.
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

check_disturbed() { # check_disturbed <wynik>: 0 = w porządku / nie dotyczy, 4 = zakłócony, 5 = brak Pythona, inne = błąd
  if [ ! -x "$PY" ]; then echo "UWAGA: brak $PY — pomijam sprawdzenie zakłóceń $1" >&2; return 5; fi
  "$PY" analysis/check_run.py "$1"
}
