#!/usr/bin/env bash
# gcp_run.sh [--max-hours H] [--pause S] [--set ZMIENNA=WARTOŚĆ]... [--keep-running] [--attach] <blok> [<blok> ...]
#
# Laptop: włącza obie maszyny, czeka na SSH, synchronizuje repozytorium (śledzone + nowe nieignorowane pliki, bez
# results/), tokeny JWT (generator) i klucz TLS (serwer), przygotowuje maszyny (obrazy Dockera, venv, klucz SSH
# generator -> serwer), po czym uruchamia na GENERATORZE w tmux kontroler infra/gcp/remote_run.sh i kończy działanie.
# Od tej chwili sterowanie jest na generatorze: laptop może spać. Kontroler kopiuje wyniki do kubełka GCS
# (co 15 min i na końcu) i na końcu, także po błędzie (trap EXIT), wyłącza serwer i generator.
# Jeżeli coś pójdzie źle PRZED przekazaniem sterowania, trap tutaj wyłącza obie maszyny.
#
# Wznowienie po przerwaniu spot / limicie czasu: to samo polecenie. run_blocks.sh pomija gotowe przebiegi
# (_meta.json z k6_exit 0), a przerwany przebieg robi od nowa.
#
#   --max-hours H   limit czasu bloków (domyślnie 11; maszyny i tak zatrzymają się po 12 h: max-run-duration)
#   --pause S       pauza między przebiegami (domyślnie 45)
#   --set V=X       zmienna bloku dla kontrolera (np. --set A1_O1_MAX=12000 --set A1_O1_RAMP=18m); wielokrotnie
#   --keep-running  nie wyłączaj maszyn po zakończeniu (diagnostyka; pamiętaj o gcp_status.sh / stop)
#   --attach        po starcie podłącz się do tmux (Ctrl+B D odłącza; sterowanie i tak zostaje na generatorze)
# Przykład (piątek, sesja 1): infra/gcp/gcp_run.sh gcp_smoke gcp_a1
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MAX_HOURS=11; PAUSE=45; KEEP=0; ATTACH=0; BLOCKS=(); SETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --max-hours) MAX_HOURS=$2; shift 2 ;;
    --pause) PAUSE=$2; shift 2 ;;
    --set) [[ "$2" =~ ^[A-Z][A-Z0-9_]*=[A-Za-z0-9._\ -]*$ ]] || { echo "zła wartość --set: $2" >&2; exit 2; }
           SETS+=("$2"); shift 2 ;;
    --keep-running) KEEP=1; shift ;;
    --attach) ATTACH=1; shift ;;
    -h|--help) sed -n 2,22p "$0"; exit 0 ;;
    *) BLOCKS+=("$1"); shift ;;
  esac
done
[ ${#BLOCKS[@]} -gt 0 ] || { echo "podaj bloki (--help)" >&2; exit 2; }
cd "$REPO"
# sprawdzenie definicji bloków lokalnie, zanim cokolwiek zacznie kosztować (bloki A2/B wymagają rates_gcp.env)
RATES_ARG=loadtests/rates.env; [ -f loadtests/rates_gcp.env ] && RATES_ARG=loadtests/rates_gcp.env
for b in "${BLOCKS[@]}"; do
  case "$b" in gcp_a2|gcp_b_mini) [ -f loadtests/rates_gcp.env ] || { echo "$b wymaga loadtests/rates_gcp.env (po gcp_a1: infra/gcp/gcp_fetch.sh)" >&2; exit 2; } ;; esac
done
# A2 w jakości docelowej tylko z zamrożonego kodu: HEAD = tag A2_TAG (v1.0-a2) i czyste drzewo (commit w _meta.json
# wskazuje wtedy dokładnie wersję z tagu); wyłączenie kontroli: A2_TAG_CHECK=0
if [[ " ${BLOCKS[*]} " == *" gcp_a2 "* ]] && [ "${A2_TAG_CHECK:-1}" = 1 ]; then
  A2_TAG=${A2_TAG:-v1.0-a2}
  [ "$(git rev-parse HEAD)" = "$(git rev-parse -q --verify "$A2_TAG^{commit}" || true)" ] \
    || { echo "gcp_a2: HEAD nie jest tagiem $A2_TAG (git tag -a $A2_TAG -m '...' po commicie rates_gcp.env)" >&2; exit 2; }
  [ -z "$(git status --porcelain)" ] || { echo "gcp_a2: niezatwierdzone zmiany w drzewie (git status) — A2 tylko z czystego $A2_TAG" >&2; exit 2; }
fi
env "${SETS[@]}" GCP_ENV=gcpcheck loadtests/run_blocks.sh --dry-run --rates "$RATES_ARG" "${BLOCKS[@]}" >/dev/null || { echo "błąd definicji bloków" >&2; exit 2; }
rm -rf results/gcpcheck results/gcpcheck_smoke
[ -f loadtests/tokens.json ] || { echo "brak loadtests/tokens.json (make tokens)" >&2; exit 2; }
# rate limit na token: najwyższy planowany ruch A2 to 0,7*12000 = 8400 req/s, przy <= 50 req/s na token potrzeba >= 168 tokenów
NTOK=$(jq '.legit | length' loadtests/tokens.json)
(( NTOK >= ${TOKENS_MIN:-168} )) || { echo "loadtests/tokens.json: $NTOK tokenów legalnych, potrzeba >= ${TOKENS_MIN:-168} (make tokens)" >&2; exit 2; }
[ -f infra/certs/server.key ] || { echo "brak infra/certs/server.key (make certs)" >&2; exit 2; }

HANDOFF=0
on_exit() {
  local rc=$?
  if [ "$HANDOFF" = 0 ] && [ "$KEEP" = 0 ]; then
    echo "gcp_run.sh: błąd przed przekazaniem sterowania (kod $rc) — wyłączam maszyny" >&2
    stop_both
  fi
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ---- 0. czy kontroler już nie działa ----
if [ "$(vm_status "$GEN_NAME")" = RUNNING ] && gssh "$GEN_NAME" "tmux has-session -t bench" 2>/dev/null; then
  echo "na generatorze działa już sesja tmux 'bench' — podgląd: infra/gcp/gcp_status.sh" >&2; HANDOFF=1; exit 1
fi

# ---- 1. reguła SSH na bieżący IP (zmiana IP domowego) ----
MYIP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32"
cur=$("${G[@]}" compute firewall-rules describe "$NAME-ssh-me" --format='value(sourceRanges)' 2>/dev/null || true)
if [ "$cur" != "$MYIP" ]; then
  echo "reguła SSH: $cur -> $MYIP"
  "${G[@]}" compute firewall-rules update "$NAME-ssh-me" --source-ranges "$MYIP" >/dev/null
fi

# ---- 2. start obu maszyn (spot: może zabraknąć maszyn w strefie) ----
echo "$(date '+%F %T') start $SERVER_NAME i $GEN_NAME ($ZONE)"
if ! out=$("${G[@]}" compute instances start "$SERVER_NAME" "$GEN_NAME" --zone "$ZONE" 2>&1); then
  echo "$out" >&2
  if grep -qE 'ZONE_RESOURCE_POOL_EXHAUSTED|does not have enough resources|STOCKOUT' <<<"$out"; then
    echo "BRAK MASZYN SPOT w $ZONE. Opcje: spróbuj za 15-30 min; inna strefa/region (README.md, 'Ryzyka');" >&2
    echo "awaryjnie na żądanie: provisioning_model = \"STANDARD\" w terraform.tfvars + gcp_up.sh (ok. 4,5x drożej)." >&2
  elif grep -qiE 'quota' <<<"$out"; then
    echo "LIMIT CPU (quota) — README.md, 'Limity CPU'." >&2
  fi
  exit 5
fi

# ---- 3. SSH ----
for vm in "$GEN_NAME" "$SERVER_NAME"; do
  for i in $(seq 40); do
    gssh "$vm" "test -f /var/lib/thesis-provisioned" >/dev/null 2>&1 && break
    [ "$i" = 40 ] && { echo "brak SSH / instalacji na $vm po ~7 min" >&2; exit 4; }
    sleep 10
  done
  echo "SSH OK: $vm"
done
RUSER=$(gssh "$GEN_NAME" whoami | tr -d '\r')

# ---- 4. synchronizacja repozytorium (bez results/, bin/; tokeny i klucz TLS osobno) ----
printf '%s\n%s\n' "$(git rev-parse HEAD)" "$(git status --porcelain | wc -l)" > .bench_commit
sync_repo() { # sync_repo <maszyna>
  { git ls-files -co --exclude-standard | grep -vE '^results/' | while IFS= read -r f; do [ -e "$f" ] && printf '%s\n' "$f"; done
    echo .bench_commit; } \
    | tar -czf - -T - | gssh "$1" "set -e; rm -rf ~/.bench_new; mkdir -p ~/.bench_new ~/masters-thesis; tar -xzf - -C ~/.bench_new; \
        rsync -a --delete --exclude /results/ --exclude /bin/ --exclude /loadtests/tokens.json --exclude /infra/certs/server.key \
          --exclude /loadtests/rates_gcp.env ~/.bench_new/ ~/masters-thesis/; rm -rf ~/.bench_new"
}
sync_repo "$GEN_NAME"; sync_repo "$SERVER_NAME"
rm -f .bench_commit
"${G[@]}" compute scp --zone "$ZONE" loadtests/tokens.json "$GEN_NAME:masters-thesis/loadtests/tokens.json" >/dev/null
"${G[@]}" compute scp --zone "$ZONE" infra/certs/server.key "$SERVER_NAME:masters-thesis/infra/certs/server.key" >/dev/null
# rates_gcp.env: wersja z laptopa ma pierwszeństwo (po przejrzeniu); bez niej zostaje wersja z generatora (make_rates.sh)
[ -f loadtests/rates_gcp.env ] && "${G[@]}" compute scp --zone "$ZONE" loadtests/rates_gcp.env "$GEN_NAME:masters-thesis/loadtests/rates_gcp.env" >/dev/null
echo "synchronizacja OK (commit $(git rev-parse --short HEAD), zmian niezatwierdzonych: $(git status --porcelain | wc -l))"

# ---- 5. przygotowanie (idempotentne) ----
gssh "$SERVER_NAME" "set -e; sudo usermod -aG docker \$USER; chmod 644 masters-thesis/infra/certs/server.key"
gssh "$SERVER_NAME" "set -e; cd masters-thesis; docker compose -f infra/docker-compose.yml --profile rest --profile graphql --profile grpc build -q; \
  docker compose -f infra/docker-compose.yml pull -q postgres"
GENKEY=$(gssh "$GEN_NAME" "set -e; [ -f ~/.ssh/bench_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/bench_ed25519 -C bench-generator; \
  grep -q 'Host $SERVER_IP' ~/.ssh/config 2>/dev/null || printf 'Host $SERVER_IP\n  User $RUSER\n  IdentityFile ~/.ssh/bench_ed25519\n  StrictHostKeyChecking accept-new\n' >> ~/.ssh/config; \
  chmod 600 ~/.ssh/config; cat ~/.ssh/bench_ed25519.pub" | tail -1)
gssh "$SERVER_NAME" "mkdir -p ~/.ssh; grep -qF '$GENKEY' ~/.ssh/authorized_keys 2>/dev/null || echo '$GENKEY' >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys"
gssh "$GEN_NAME" "set -e; ssh -o BatchMode=yes $SERVER_IP 'docker ps >/dev/null' && echo 'SSH generator -> serwer OK'; \
  [ -x ~/venv-thesis/bin/python ] || { python3 -m venv ~/venv-thesis && ~/venv-thesis/bin/pip install -q -r masters-thesis/analysis/requirements.txt; }; \
  cd masters-thesis/app && go build -o ../bin/seed ./cmd/seed"

# ---- 6. przekazanie sterowania generatorowi ----
SETQ=""; for kv in "${SETS[@]}"; do SETQ+=" '$kv'"; done   # apostrofy: wartości ze spacjami przechodzą przez ssh i tmux
ARGS="--max-hours $MAX_HOURS --pause $PAUSE ${BLOCKS[*]}"
gssh "$GEN_NAME" "cd masters-thesis && tmux new-session -d -s bench \
  \"env$SETQ SERVER=$SERVER_IP BUCKET=$BUCKET ZONE=$ZONE SERVER_NAME=$SERVER_NAME GEN_NAME=$GEN_NAME KEEP_RUNNING=$KEEP \
    infra/gcp/remote_run.sh $ARGS 2>&1 | tee -a ~/bench_controller.log\""
HANDOFF=1
echo
echo "$(date '+%F %T') kontroler działa na $GEN_NAME (tmux 'bench'): $ARGS"
echo "  stan:      infra/gcp/gcp_status.sh"
echo "  podgląd:   gcloud compute ssh $GEN_NAME --zone $ZONE --project $PROJECT -- -t tmux attach -t bench"
echo "  wyniki:    infra/gcp/gcp_fetch.sh   (z kubełka gs://$BUCKET, maszyny mogą być wyłączone)"
echo "  przerwij:  gcloud compute ssh $GEN_NAME --zone $ZONE --project $PROJECT -- tmux send-keys -t bench C-c"
[ "$ATTACH" = 1 ] && "${G[@]}" compute ssh "$GEN_NAME" --zone "$ZONE" -- -t tmux attach -t bench
exit 0
