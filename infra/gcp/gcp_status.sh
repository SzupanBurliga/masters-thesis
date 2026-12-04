#!/usr/bin/env bash
# gcp_status.sh — stan maszyn i kontrolera. TERMINATED = wyłączona (płacisz tylko za dyski 2 x 30 GB).
# Ręcznie, bez skryptu:
#   gcloud compute instances list --project <projekt> --filter="labels.project=thesis-bench" \
#     --format="table(name,zone.basename(),status,scheduling.provisioningModel,lastStopTimestamp)"
set -euo pipefail
source "$(dirname "$0")/lib.sh"
"${G[@]}" compute instances list --filter="labels.project=$NAME" \
  --format="table(name,zone.basename(),status,machineType.basename(),scheduling.provisioningModel,lastStartTimestamp,lastStopTimestamp)"
running=$("${G[@]}" compute instances list --filter="labels.project=$NAME AND status!=TERMINATED" --format='value(name)')
if [ -z "$running" ]; then echo "OK: wszystkie maszyny wyłączone (TERMINATED)"; else echo "WŁĄCZONE (naliczany CPU): $running"; fi
echo "--- kontroler (gs://$BUCKET/status.txt) ---"
gcloud storage cat "gs://$BUCKET/status.txt" 2>/dev/null | tail -8 || echo "(brak)"
if [ "$(vm_status "$GEN_NAME")" = RUNNING ]; then
  # Ostatnio zmieniany log bloku i wiersze stanu z CAŁEGO logu (wcześniej: ostatnie 6 linii każdego logu, a w trakcie
  # przebiegu są to zwykle komunikaty run_experiment.sh/seed bez START/OK, więc filtr nie zostawiał nic, a przy kilku
  # plikach tail dokładał nagłówki "==>"); do tego ekran sesji tmux "bench" (stan na żywo).
  echo "--- ostatnie przebiegi (generator) ---"
  gssh "$GEN_NAME" 'cd masters-thesis || exit 0
    f=$(ls -t results/blocks_logs/*.log 2>/dev/null | head -n 1)
    if [ -z "$f" ]; then echo "(brak logów bloków w results/blocks_logs)"
    else echo "log: $f (zmieniony $(date -r "$f" "+%F %T"))"
      grep -aE "== blok|sesja|START|OK|BŁĄD|ZAKŁ|POMIN|PRZERW|bramka" "$f" | tail -n 8; fi
    echo "--- tmux bench (ekran) ---"
    if tmux has-session -t bench 2>/dev/null; then tmux capture-pane -p -t bench | grep -v "^[[:space:]]*$" | tail -n 6
    else echo "(brak sesji tmux bench)"; fi' 2>/dev/null || echo "(brak połączenia SSH z $GEN_NAME)"
fi
