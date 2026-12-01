#!/usr/bin/env bash
# Wspólne dla gcp_*.sh (na laptopie): konfiguracja z infra/gcp/gcp.env (terraform output -raw env_file).
GCP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$GCP_DIR/../.." && pwd)
[ -f "$GCP_DIR/gcp.env" ] || { echo "brak $GCP_DIR/gcp.env — najpierw infra/gcp/gcp_up.sh" >&2; exit 2; }
# shellcheck disable=SC1091
source "$GCP_DIR/gcp.env"
command -v gcloud >/dev/null || { echo "brak gcloud (Google Cloud CLI)" >&2; exit 2; }
G=(gcloud --project "$PROJECT" --quiet)
gssh() { # gssh <maszyna> <polecenie>  (gcloud compute ssh: klucze i zewnętrzny IP obsługuje gcloud)
  local vm=$1; shift
  "${G[@]}" compute ssh "$vm" --zone "$ZONE" --ssh-flag=-oConnectTimeout=10 --ssh-flag=-oServerAliveInterval=15 --command "$*"
}
vm_status() { "${G[@]}" compute instances describe "$1" --zone "$ZONE" --format='value(status)' 2>/dev/null || echo "?"; }
stop_both() {
  echo "zatrzymuję $SERVER_NAME i $GEN_NAME"
  "${G[@]}" compute instances stop "$SERVER_NAME" "$GEN_NAME" --zone "$ZONE" --async >/dev/null 2>&1 || true
}
