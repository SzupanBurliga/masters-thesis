#!/usr/bin/env bash
# gcp_fetch.sh — pobiera wyniki z kubełka (gs://$BUCKET/results -> results/, bez usuwania lokalnych plików).
# Maszyny mogą być wyłączone. Jeśli po A1 powstał results/gcp/rates_gcp.env, a loadtests/rates_gcp.env jeszcze nie ma,
# pokazuje go i podpowiada skopiowanie (świadoma decyzja przed A2).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cd "$REPO"
gcloud storage rsync --recursive "gs://$BUCKET/results" results
gcloud storage cat "gs://$BUCKET/status.txt" 2>/dev/null | tail -5 || true
du -sh results/gcp* 2>/dev/null || true
if [ -f results/gcp/rates_gcp.env ] && ! cmp -s results/gcp/rates_gcp.env loadtests/rates_gcp.env; then
  echo; cat results/gcp/rates_gcp.env
  echo "Nowe punkty nasycenia z A1 na GCP. Po przejrzeniu: cp results/gcp/rates_gcp.env loadtests/rates_gcp.env (i commit)."
fi
