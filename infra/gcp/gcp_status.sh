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
  echo "--- ostatnie przebiegi (generator) ---"
  gssh "$GEN_NAME" "cd masters-thesis && tail -n 6 results/blocks_logs/gcp_*.log 2>/dev/null | grep -E 'START|OK|BŁĄD|ZAKŁ|POMIN|PRZERW|==>' | tail -8" 2>/dev/null || true
fi
