#!/usr/bin/env bash
# reset_db.sh — przywraca bazę do stanu początkowego przed serią: usuwa kontenery i wolumen pgdata
# (docker compose down -v), uruchamia Postgresa od zera (schemat z app/migrations), czeka na healthy, ładuje seed
# (ziarno 42) i sprawdza liczności tabel. SERVER=<adres> = baza na zdalnym serwerze (jak w run_experiment.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
SERVER=${SERVER:-}; SERVER_REPO=${SERVER_REPO:-masters-thesis}
DC="env PG_CPUS=${PG_CPUS:-3} docker compose -f infra/docker-compose.yml --profile rest --profile graphql --profile grpc --profile monitoring"
if [ -n "$SERVER" ]; then
  TARGET=$SERVER; srv() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$SERVER" "cd $SERVER_REPO && $1"; }
else
  TARGET=localhost; srv() { bash -c "$1"; }
fi
srv "$DC down -v --remove-orphans >/dev/null 2>&1; $DC up -d postgres >/dev/null 2>&1"
for _ in $(seq 60); do
  st=$(srv "docker inspect -f '{{.State.Health.Status}}' infra-postgres-1" 2>/dev/null || true)
  [ "$st" = healthy ] && break; sleep 2
done
[ "$st" = healthy ] || { echo "reset_db: Postgres nie wstał" >&2; exit 1; }
mkdir -p bin && (cd app && go build -o ../bin/seed ./cmd/seed)
DB_URL="postgres://postgres:test@${TARGET}:5432/shop" ./bin/seed >/dev/null
counts=$(srv "docker exec infra-postgres-1 psql -U postgres -d shop -Atc \"select (select count(*) from users)||' '||(select count(*) from products)||' '||(select count(*) from orders)||' '||(select count(*) from order_items)\"")
[ "$counts" = "10000 5000 50000 200000" ] || { echo "reset_db: nieoczekiwane liczności (users products orders items): $counts" >&2; exit 1; }
echo "$(date '+%F %T') reset_db: baza od zera, seed OK ($counts) na ${SERVER:-localhost}"
