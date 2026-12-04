#!/usr/bin/env bash
# gcp_fetch.sh [--ceiling] [--all] — pobiera wyniki z kubełka do results/ (bez usuwania lokalnych plików).
# Maszyny mogą być wyłączone. Domyślnie tylko to, co potrzebne do analizy:
#   results/gcp (bez seria_*/ceiling*/), results/gcp_bmini (pilotaż serii B), results/blocks_logs.
#   --ceiling  także rampy A1 z innym sufitem (results/gcp/seria_a/ceiling<N>k/)
#   --all      całe gs://<kubełek>/results (także gcp_smoke, archiwa *_broken, *_app2cpu itp.)
# Jeśli po A1 powstał results/gcp/rates_gcp.env różny od loadtests/rates_gcp.env, pokazuje go i podpowiada skopiowanie
# (świadoma decyzja przed A2).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cd "$REPO"
CEIL=0; ALL=0
for a in "$@"; do
  case "$a" in --ceiling) CEIL=1 ;; --all) ALL=1 ;; -h|--help) sed -n 2,9p "$0"; exit 0 ;; *) echo "nieznana opcja $a" >&2; exit 2 ;; esac
done
GCP_ENV=${GCP_ENV:-gcp}
if [ "$ALL" = 1 ]; then
  gcloud storage rsync --recursive "gs://$BUCKET/results" results
else
  EX=(); [ "$CEIL" = 1 ] || EX=(--exclude '^seria_[a-z]+/ceiling[^/]*/.*')
  for d in "$GCP_ENV" "${GCP_ENV}_bmini" blocks_logs; do
    if gcloud storage ls "gs://$BUCKET/results/$d/" >/dev/null 2>&1; then
      mkdir -p "results/$d"
      if [ "$d" = blocks_logs ]; then gcloud storage rsync --recursive "gs://$BUCKET/results/$d" "results/$d"
      else gcloud storage rsync --recursive "${EX[@]}" "gs://$BUCKET/results/$d" "results/$d"; fi
    else
      echo "(brak gs://$BUCKET/results/$d)"
    fi
  done
fi
gcloud storage cat "gs://$BUCKET/status.txt" 2>/dev/null | tail -5 || true
du -sh results/gcp* 2>/dev/null || true
if [ -f "results/$GCP_ENV/rates_gcp.env" ] && ! cmp -s "results/$GCP_ENV/rates_gcp.env" loadtests/rates_gcp.env; then
  echo; cat "results/$GCP_ENV/rates_gcp.env"
  echo "Nowe punkty nasycenia z A1 na GCP. Po przejrzeniu: cp results/$GCP_ENV/rates_gcp.env loadtests/rates_gcp.env (i commit)."
fi
