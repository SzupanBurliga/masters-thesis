#!/usr/bin/env bash
# gcp_up.sh — tworzy środowisko (terraform init/plan/apply) z bieżącym publicznym IP w regule SSH i zapisuje gcp.env.
# TWORZY PŁATNE ZASOBY. Uruchamiać dopiero po akceptacji kosztów (README.md). Maszyny po instalacji same się wyłączają.
# Ponowne uruchomienie (np. zmiana IP domowego) tylko aktualizuje regułę SSH.
set -euo pipefail
cd "$(dirname "$0")"
[ -f terraform.tfvars ] || { echo "brak terraform.tfvars (wzór: terraform.tfvars.example)" >&2; exit 2; }
export TF_VAR_my_ip_cidr="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32"
echo "Moje IP: $TF_VAR_my_ip_cidr"
terraform init -upgrade
terraform plan -out=tfplan
read -r -p "Utworzyć/zmienić powyższe zasoby (płatne)? Wpisz 'tak': " ok
[ "$ok" = "tak" ] || { echo "przerwano"; exit 1; }
terraform apply tfplan
terraform output -raw env_file > gcp.env
cat gcp.env
echo "Instalacja na maszynach trwa ok. 5 min; potem same się wyłączają (stan TERMINATED). Sprawdź: ./gcp_status.sh"
