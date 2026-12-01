#!/usr/bin/env bash
# pick_zone.sh [region] — TYLKO ODCZYT. Strefy regionu, w których są n2-highcpu-32 i n2-highcpu-8 oraz platforma
# Intel Ice Lake. Dostępności maszyn SPOT nie da się sprawdzić z góry: wychodzi przy starcie (ZONE_RESOURCE_POOL_EXHAUSTED).
# Wtedy: inna strefa z listy (zmiana `zone` w terraform.tfvars + terraform apply, maszyny powstają od nowa) albo region
# europe-west4. Przykład: infra/gcp/pick_zone.sh europe-west1
set -euo pipefail
REGION=${1:-europe-west1}
PROJ=${PROJECT:-$(gcloud config get-value project 2>/dev/null)}
echo "projekt $PROJ, region $REGION"
for z in $(gcloud compute zones list --project "$PROJ" --filter="region:$REGION AND status=UP" --format='value(name)' | sort); do
  plat=$(gcloud compute zones describe "$z" --project "$PROJ" --format='value(availableCpuPlatforms)')
  ok=1
  for t in n2-highcpu-32 n2-highcpu-8; do
    gcloud compute machine-types describe "$t" --zone "$z" --project "$PROJ" --format='value(name)' >/dev/null 2>&1 || ok=0
  done
  il=$([[ "$plat" == *"Ice Lake"* ]] && echo tak || echo nie)
  printf "%-18s N2: %-3s Ice Lake: %s\n" "$z" "$([ $ok = 1 ] && echo tak || echo nie)" "$il"
done
echo "Limity CPU w regionie (potrzeba >= 40: 32 + 8):"
gcloud compute regions describe "$REGION" --project "$PROJ" --format=json \
  | jq -r '.quotas[] | select(.metric|test("^(CPUS|N2_CPUS|PREEMPTIBLE_CPUS)$")) | "  \(.metric): \(.usage)/\(.limit)"'
gcloud compute project-info describe --project "$PROJ" --format=json \
  | jq -r '.quotas[] | select(.metric=="CPUS_ALL_REGIONS") | "  CPUS_ALL_REGIONS (globalny): \(.usage)/\(.limit)"'
