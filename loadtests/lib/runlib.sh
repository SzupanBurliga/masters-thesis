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

cpu_conflict() { # cpu_conflict <wynik>: 0 (konflikt), gdy gotowy przebieg ma inny limit CPU aplikacji niż bieżący APP_CPUS.
  # Brak app_cpus w _meta.json = 2 (wszystkie przebiegi sprzed parametru APP_CPUS miały aplikację z 2 CPU).
  # Taki przebieg done_run uznałby za gotowy i pominął, mieszając wyniki z różnych konfiguracji sprzętowych.
  done_run "$1" || return 1
  local c; c=$(jq -r '.app_cpus // 2' "$1_meta.json" 2>/dev/null) || return 1
  [ "$c" != "${APP_CPUS:-2}" ]
}

ceil_mismatch() { # ceil_mismatch <wynik> <sufit>: 0, gdy gotowy przebieg rampy ma inny sufit (params.MAXRATE) niż <sufit>.
  # Np. rampy REST O1 do 12 000 przed dogrywką do 18 000: done_run uznałby je za gotowe, a saturation.py zmieszałby je
  # z nowymi. Przebieg bez params.MAXRATE (stały ruch) nie jest konfliktem.
  done_run "$1" || return 1
  local m; m=$(jq -r '.params.MAXRATE // empty' "$1_meta.json" 2>/dev/null) || return 1
  [ -n "$m" ] && [ "$m" != "$2" ]
}

frac_conflict() { # frac_conflict <wynik> <frakcja>: 0 (konflikt), gdy gotowy przebieg stałego ruchu A2 ma inną frakcję SAT
  # (params.LOAD_FRAC) niż <frakcja>. Brak LOAD_FRAC = 0.7 (A2 sprzed parametru A2_FRAC liczyło 70% SAT).
  done_run "$1" || return 1
  local f; f=$(jq -r '.params.LOAD_FRAC // "" | if . == "" then "0.7" else . end' "$1_meta.json" 2>/dev/null) || return 1
  [ "$f" != "$2" ]
}

park_ceiling() { # park_ceiling <wynik>: pliki przebiegu do <seria>/ceiling<N>k/ (N = jego sufit / 1000), nazwy bez zmian.
  # saturation.py czyta tylko katalog serii (bez podkatalogów), run_blocks.sh wykona przebieg od nowa. Wypisuje cel.
  local f=$1 m d x
  m=$(jq -r '.params.MAXRATE' "${f}_meta.json") || return 1
  if [[ "$m" =~ ^[0-9]+000$ ]]; then d="$(dirname "$f")/ceiling$((m / 1000))k"; else d="$(dirname "$f")/ceiling${m}"; fi
  [ -e "$d/$(basename "$f")_meta.json" ] && { echo "BŁĄD: $d/$(basename "$f") już istnieje — nie nadpisuję" >&2; return 1; }
  mkdir -p "$d"
  for x in "${RUN_SUFFIXES[@]}"; do [ -e "${f}${x}" ] && mv "${f}${x}" "$d/"; done
  echo "sufit $m: ${f} -> $d/"
}

archive_other_cpus() { # archive_other_cpus <archiwum> <env>...: results/<env> z choć jednym gotowym przebiegiem o innym
  # APP_CPUS (cpu_conflict) przenosi w całości do <archiwum>/<env>, a logi bloków results/blocks_logs/<env>{.,_}*
  # do <archiwum>/blocks_logs/; wypisuje, co przeniósł. Na generatorze GCP (remote_run.sh): dysk jest trwały, a
  # sync_results wysyła całe results/ do kubełka, więc stare wyniki z 2 CPU wróciłyby tam po usunięciu z kubełka.
  # Archiwum leży poza results/ (nie trafia do kubełka). Wołać z katalogu repozytorium.
  local dst=$1 e m f; shift
  for e in "$@"; do
    [ -d "results/$e" ] || continue
    while IFS= read -r m; do
      cpu_conflict "${m%_meta.json}" || continue
      mkdir -p "$dst/blocks_logs" && mv "results/$e" "$dst/$e" && echo "results/$e -> $dst/$e"
      for f in results/blocks_logs/"$e".* results/blocks_logs/"$e"_*; do
        [ -e "$f" ] && mv "$f" "$dst/blocks_logs/" && echo "$f -> $dst/blocks_logs/"
      done
      break
    done < <(find "results/$e" -name '*_meta.json' | sort)
  done
  return 0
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
