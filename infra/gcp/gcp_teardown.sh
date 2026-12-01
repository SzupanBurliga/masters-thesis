#!/usr/bin/env bash
# gcp_teardown.sh — usuwa WSZYSTKIE zasoby środowiska: maszyny, dyski, sieć, reguły zapory, konto usługi, kubełek
# z wynikami (najpierw pobiera wyniki na laptop), budżet. 1) terraform destroy; 2) kontrola przez gcloud
# i awaryjne usunięcie po nazwach/etykiecie (gdyby stan Terraform zaginął); 3) lista tego, co zostało.
set -uo pipefail
cd "$(dirname "$0")"
source ./lib.sh
read -r -p "Usunąć WSZYSTKIE zasoby '$NAME' w projekcie $PROJECT (także kubełek z wynikami)? Wpisz 'usuń': " ok
[ "$ok" = "usuń" ] || { echo "przerwano"; exit 1; }

echo "== 1. pobieram wyniki z gs://$BUCKET"
if gcloud storage ls "gs://$BUCKET" >/dev/null 2>&1; then
  ./gcp_fetch.sh || { read -r -p "Pobranie wyników nie powiodło się. Mimo to usuwać? Wpisz 'tak': " a; [ "$a" = tak ] || exit 1; }
fi

echo "== 2. terraform destroy"
if [ -f terraform.tfstate ]; then
  export TF_VAR_my_ip_cidr=${TF_VAR_my_ip_cidr:-127.0.0.1/32}
  terraform destroy -auto-approve || echo "UWAGA: terraform destroy nie powiódł się — sprzątam przez gcloud"
fi

echo "== 3. kontrola i sprzątanie awaryjne"
for vm in $("${G[@]}" compute instances list --filter="labels.project=$NAME" --format='value(name,zone.basename())' | tr '\t' ':'); do
  "${G[@]}" compute instances delete "${vm%%:*}" --zone "${vm##*:}" --delete-disks=all
done
for d in $("${G[@]}" compute disks list --filter="labels.project=$NAME" --format='value(name,zone.basename())' | tr '\t' ':'); do
  "${G[@]}" compute disks delete "${d%%:*}" --zone "${d##*:}"
done
for fw in "$NAME-ssh-me" "$NAME-internal"; do "${G[@]}" compute firewall-rules delete "$fw" 2>/dev/null; done
"${G[@]}" compute networks subnets delete "$NAME-subnet" --region "$REGION" 2>/dev/null
"${G[@]}" compute networks delete "$NAME-net" 2>/dev/null
gcloud storage rm --recursive "gs://$BUCKET" --quiet 2>/dev/null
"${G[@]}" iam service-accounts delete "$NAME-vm@$PROJECT.iam.gserviceaccount.com" 2>/dev/null

echo "== 4. co zostało (powinno być pusto):"
"${G[@]}" compute instances list --filter="labels.project=$NAME" --format='value(name,status)'
"${G[@]}" compute disks list --filter="labels.project=$NAME" --format='value(name)'
"${G[@]}" compute addresses list --format='value(name,status)'
"${G[@]}" compute networks list --filter="name=$NAME-net" --format='value(name)'
gcloud storage ls --project "$PROJECT" 2>/dev/null | grep "$NAME" || true
echo "Budżet usuwa terraform destroy; sprawdź: gcloud billing budgets list --billing-account=<ID>"
echo "Najpewniej: usuń cały projekt (gcloud projects delete $PROJECT) — kończy WSZYSTKIE opłaty w projekcie."
