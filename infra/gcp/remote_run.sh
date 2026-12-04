#!/usr/bin/env bash
# remote_run.sh [--max-hours H] [--pause S] <blok> ... — kontroler pomiarów NA GENERATORZE (uruchamia go gcp_run.sh
# w tmux "bench"; laptop może być wyłączony). Kolejno:
#   1. loadtests/run_blocks.sh --reset-db (baza od zera przed każdym blokiem; zakłócone przebiegi ponawiane)
#      z SERVER=<IP wewnętrzny serwera>; docker stats + vmstat na serwerze, vmstat na generatorze (run_experiment.sh);
#   2. po bloku gcp_a1: loadtests/make_rates.sh -> results/gcp/rates_gcp.env (do przejrzenia na laptopie);
#   3. wyniki do gs://$BUCKET/results co 15 min i na końcu; stan w gs://$BUCKET/status.txt;
#   4. trap EXIT (także błąd, Ctrl+C w tmux, przerwanie spot): kopia wyników, stop serwera, wyłączenie generatora.
# Wymaga zmiennych: SERVER BUCKET ZONE SERVER_NAME GEN_NAME; KEEP_RUNNING=1 = bez wyłączania (diagnostyka).
# APP_CPUS: limit CPU aplikacji (domyślnie tu 1).
set -uo pipefail
cd "$(dirname "$0")/../.."
: "${SERVER:?}" "${BUCKET:?}" "${ZONE:?}" "${SERVER_NAME:?}" "${GEN_NAME:?}"
export SERVER OVERHEAD_S=${OVERHEAD_S:-45} GCP_ENV=${GCP_ENV:-gcp}
# aplikacja na GCP: 1 CPU (A1 z 2 CPU nie nasyciła się do sufitu rampy: O1 12 000, O3 4 000 RPS; teraz sufit O3 6000); lokalnie 2.
# Zmiana: gcp_run.sh --set APP_CPUS=<n>. Sprawdzane w każdym przebiegu (run_experiment.sh) i w bramce gcp_smoke.
export APP_CPUS=${APP_CPUS:-1}
RATES=loadtests/rates_gcp.env; [ -f "$RATES" ] || RATES=loadtests/rates.env
# dysk generatora jest trwały: wyniki z innym APP_CPUS (np. A1 z 2 CPU, 2 XII 2026) poza results/, żeby sync_results
# nie przywrócił ich w kubełku i żeby run_blocks.sh nie zatrzymał się na nich kodem 3 (kopia jest w kubełku/laptopie)
source loadtests/lib/runlib.sh
ARCH=$(archive_other_cpus "$HOME/results_old/$(date +%Y%m%d_%H%M%S)_app_cpus_inne" "$GCP_ENV" "${GCP_ENV}_smoke" "${GCP_ENV}_bmini")
mkdir -p "results/$GCP_ENV"
ST=results/$GCP_ENV/controller_status.txt

status() {
  echo "$(date '+%F %T') $*" | tee -a "$ST"
  gcloud storage cp "$ST" "gs://$BUCKET/status.txt" --quiet >/dev/null 2>&1 || true
}
# nieudana kopia: na ekran (stderr) i do status.txt z godziną (status), żeby po sesji było widać, ile razy wystąpiła;
# końcowa kopia w finish idzie po wierszu "UWAGA: CPU generatora..." i przed "KONIEC", więc jej wynik też widać w kolejności
sync_results() {
  gcloud storage rsync --recursive results "gs://$BUCKET/results" --quiet >/dev/null 2>&1 && return 0
  echo "UWAGA: kopia do gs://$BUCKET nie powiodła się" >&2
  status "UWAGA: kopia do gs://$BUCKET/results nie powiodła się${1:+ ($1)}"
}

SYNC_PID=""
finish() {
  local rc=$?
  trap - EXIT INT TERM
  [ -n "$SYNC_PID" ] && kill "$SYNC_PID" 2>/dev/null
  # przebiegi, w których generator mógł być wąskim gardłem (90. percentyl CPU >= 60%)
  local hot
  hot=$(find results/"$GCP_ENV"* -name '*_meta.json' -newer "$ST.start" 2>/dev/null | xargs -r jq -r \
        'select((.gen_cpu_busy_p90 // 0) >= 60) | "\(.series)/\(.iface)_\(.tag)_\(.config)_\(.rep) p90=\(.gen_cpu_busy_p90)"' 2>/dev/null)
  [ -n "$hot" ] && status "UWAGA: CPU generatora p90 >= 60% w przebiegach: $(echo "$hot" | tr '\n' ';')"
  sync_results "końcowa"
  status "KONIEC (kod $rc); wyniki w gs://$BUCKET/results"
  if [ "${KEEP_RUNNING:-0}" = 1 ]; then status "KEEP_RUNNING=1 — maszyny zostają włączone!"; return; fi
  status "wyłączam $SERVER_NAME i $GEN_NAME"
  gcloud compute instances stop "$SERVER_NAME" --zone "$ZONE" --async --quiet >/dev/null 2>&1 || ssh -o BatchMode=yes "$SERVER" 'sudo poweroff' || true
  sudo poweroff
}
trap finish EXIT
trap 'echo "przerwano — kończę po bieżącym kroku" >&2' INT   # Ctrl+C w tmux: run_blocks.sh przerywa przebieg, potem finish
trap 'exit 143' TERM                                            # wyłączanie maszyny (np. przerwanie spot)

touch "$ST.start"
status "START na $(hostname): $* (serwer $SERVER, rates $RATES, APP_CPUS $APP_CPUS, commit $(sed -n 1p .bench_commit 2>/dev/null))"
[ -n "$ARCH" ] && status "przeniesione wyniki z innym APP_CPUS niż $APP_CPUS (poza results/, nie do kubełka): $(echo "$ARCH" | tr '\n' ';')"
( while sleep 900; do sync_results "okresowa"; done ) & SYNC_PID=$!

loadtests/run_blocks.sh --reset-db --rates "$RATES" "$@"
rc=$?
status "run_blocks.sh zakończony kodem $rc"

if [[ " $* " == *" gcp_a1 "* ]]; then
  if loadtests/make_rates.sh "$GCP_ENV" "results/$GCP_ENV/rates_gcp.env" >> "$ST" 2>&1; then
    status "punkty nasycenia: results/$GCP_ENV/rates_gcp.env (przejrzyj i skopiuj do loadtests/rates_gcp.env)"
  else
    status "make_rates.sh: brak kompletu punktów nasycenia (szczegóły wyżej) — A2/B wstrzymane"
  fi
fi
exit "$rc"
