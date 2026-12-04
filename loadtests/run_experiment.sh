#!/usr/bin/env bash
# run_experiment.sh <env> <seria> <iface> <op|tag> <cfg> <rep> <rate>
# Dodatkowe parametry scenariusza przekazuj zmiennymi środowiskowymi (np. ATTACK_RATE, SIZE, VARIANT, LEVEL).
# MONITORING=1 włącza podgląd na żywo (Prometheus + cAdvisor + Grafana na http://localhost:3000); domyślnie wyłączony,
# bo obciąża tę samą maszynę. Stos zostaje uruchomiony po przebiegu (zatrzymanie: make monitoring-down).
# Zmienna TAG zastępuje <op> w nazwie plików. Przykład:
#   loadtests/run_experiment.sh local seria_a rest O1 C0 1 200
#
# Tryb dwóch maszyn (GCP): SERVER=<adres serwera> (np. IP wewnętrzny). Polecenia serwerowe (docker compose, docker stats,
# vmstat, docker inspect/logs) idą przez `ssh $SERVER` (klucz i użytkownik z ~/.ssh/config), w katalogu SERVER_REPO
# (domyślnie masters-thesis w katalogu domowym). k6 i seed działają lokalnie (generator) i łączą się z $SERVER.
# Pliki *_resources.csv, *_pg_resources.csv, *_hostcpu.txt (CPU serwera) powstają na serwerze i są kopiowane tutaj;
# CPU generatora (vmstat) zapisuje *_gencpu.txt. Puste SERVER = jedna maszyna, jak dotąd.
set -euo pipefail
ENVNAME=$1; SERIES=$2; IFACE=$3; OP=$4; CFG=$5; REP=$6; RATE=$7
TAG=${TAG:-$OP}
WARMUP=${WARMUP:-120s}; DURATION=${DURATION:-600s}; COOLDOWN=${COOLDOWN:-120s}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
source loadtests/lib/runlib.sh

case "$CFG" in
  C0) FL=(false false false false false) ;;
  C1) FL=(true  false false false false) ;;
  C2) FL=(true  true  false false false) ;;
  C3) FL=(true  true  true  false false) ;;
  C4) FL=(true  true  true  true  false) ;;
  C5) FL=(true  true  true  true  true)  ;;
  *) echo "nieznana konfiguracja $CFG" >&2; exit 2 ;;
esac
export TLS_ENABLED=${FL[0]} AUTH_ENABLED=${FL[1]} VALIDATION_ENABLED=${FL[2]} RATELIMIT_ENABLED=${FL[3]} COMPLEXITY_ENABLED=${FL[4]}

case "$IFACE" in rest) PORT=8443;; graphql) PORT=8444;; grpc) PORT=8445;; *) echo "zły interfejs" >&2; exit 2;; esac
MPORT=$((PORT + 658))  # port metryk aplikacji na hoście: 9101/9102/9103 (infra/docker-compose.yml)
# limit CPU aplikacji (docker compose cpus) i GOMAXPROCS: domyślnie 2 (wyniki lokalne), na GCP 1 (remote_run.sh)
APP_CPUS=${APP_CPUS:-2}
[[ "$APP_CPUS" =~ ^[1-9][0-9]*$ ]] || { echo "APP_CPUS musi być dodatnią liczbą całkowitą (jest: $APP_CPUS)" >&2; exit 2; }
CTR="infra-app-${IFACE}-1"
OUTDIR="results/${ENVNAME}/${SERIES}"; mkdir -p "$OUTDIR"
OUT="${OUTDIR}/${IFACE}_${TAG}_${CFG}_${REP}"

# ---- gdzie działa serwer: lokalnie (bash) albo przez ssh ----
SERVER=${SERVER:-}
SERVER_REPO=${SERVER_REPO:-masters-thesis}
if [ -n "$SERVER" ]; then
  TARGET=$SERVER
  srv() { ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 "$SERVER" "cd $SERVER_REPO && $1"; }
else
  TARGET=localhost
  srv() { bash -c "$1"; }
fi
# zmienne docker compose przekazywane jawnie (przez ssh środowisko się nie dziedziczy)
DCENV="TLS_ENABLED=$TLS_ENABLED AUTH_ENABLED=$AUTH_ENABLED VALIDATION_ENABLED=$VALIDATION_ENABLED"
DCENV+=" RATELIMIT_ENABLED=$RATELIMIT_ENABLED COMPLEXITY_ENABLED=$COMPLEXITY_ENABLED PG_CPUS=${PG_CPUS:-3} APP_CPUS=$APP_CPUS"
for v in PG_PRELOAD JWT_SECRET HTTP2_ENABLED RATELIMIT_RPS RATELIMIT_BURST MAX_BODY_BYTES MAX_DEPTH MAX_COST; do
  [ -n "${!v:-}" ] && DCENV+=" $v=${!v}"
done
DC="env $DCENV docker compose -f infra/docker-compose.yml"

if [ -z "$SERVER" ]; then [ -f infra/certs/server.crt ] || make certs >/dev/null; fi
[ -f loadtests/tokens.json ] || make tokens >/dev/null
# Ważność tokenów JWT: wygasłe tokeny dają same 401 w C2-C5 przy k6 exit 0, więc przerywamy z wyprzedzeniem.
TOKEN_MIN_LEFT=${TOKEN_MIN_LEFT:-172800}  # 48 h w sekundach
TOKEN_EXP=$(jq -r '.legit[0] | split(".")[1] | gsub("-";"+") | gsub("_";"/") | @base64d | fromjson | .exp' loadtests/tokens.json 2>/dev/null || true)
if ! [[ "$TOKEN_EXP" =~ ^[0-9]+$ ]]; then
  echo "BŁĄD: nie można odczytać exp z loadtests/tokens.json (uszkodzony plik?). Wygeneruj tokeny: make tokens" >&2; exit 3
fi
if (( TOKEN_EXP - $(date +%s) < TOKEN_MIN_LEFT )); then
  echo "BŁĄD: tokeny JWT w loadtests/tokens.json wygasają $(date -d "@$TOKEN_EXP" '+%F %T %Z') (zostało mniej niż $((TOKEN_MIN_LEFT/3600)) h)." >&2
  echo "      Wygeneruj nowe: make tokens TOKENS_TTL=<np. 2160h>  (z tym samym JWT_SECRET co serwer)" >&2
  exit 3
fi
# Rate limit (C4/C5) działa na token (sub z JWT), a k6 rozkłada legalny ruch po wszystkich tokenach z tokens.json.
# Za mało tokenów = legalny ruch sam trafia w limit (429) i mierzymy limit zamiast narzutu. Próg: TOKEN_MAX_RPS req/s na token.
if [ "$RATELIMIT_ENABLED" = true ]; then
  # domyślne wartości jak w skryptach k6 (LEGIT_RATE, BG_RATE: 50; MODE=ramp: MAXRATE 2000)
  case "$SERIES" in
    seria_a) if [ "${MODE:-const}" = ramp ]; then LEGIT_RPS=${MAXRATE:-2000}; else LEGIT_RPS=$RATE; fi ;;
    seria_b) LEGIT_RPS=${LEGIT_RATE:-50} ;;
    *) LEGIT_RPS=${BG_RATE:-50} ;;
  esac
  NTOK=$(jq '.legit | length' loadtests/tokens.json)
  if (( LEGIT_RPS > NTOK * ${TOKEN_MAX_RPS:-50} )); then
    echo "BŁĄD: $LEGIT_RPS req/s legalnych na $NTOK tokenów = $((LEGIT_RPS / NTOK)) req/s na token (> ${TOKEN_MAX_RPS:-50})." >&2
    echo "      Wygeneruj więcej tokenów: make tokens TOKENS_N=<n>" >&2
    exit 3
  fi
fi
if [ -n "$SERVER" ] && ! srv true; then echo "BŁĄD: brak połączenia ssh z serwerem $SERVER" >&2; exit 3; fi
mkdir -p bin && (cd app && go build -o ../bin/seed ./cmd/seed)

MONITORING=${MONITORING:-0}
if [ "$MONITORING" = "1" ]; then
  srv "$DC --profile monitoring up -d >/dev/null"
elif [ -n "$(srv "$DC --profile monitoring ps -q prometheus grafana 2>/dev/null" || true)" ]; then
  echo "UWAGA: stos monitoringu działa, a MONITORING=0 — pomiar będzie zakłócony (make monitoring-down)" >&2
fi

# 1-4: czysty stan, start, seed
srv "$DC --profile $IFACE down >/dev/null 2>&1 || true"
srv "$DC --profile $IFACE up -d app-${IFACE} >/dev/null"
DB_URL="postgres://postgres:test@${TARGET}:5432/shop" ./bin/seed > "${OUT}_seed.txt"
WAIT_HOST=$TARGET loadtests/wait_ready.sh "$IFACE"
# Faktyczny limit CPU kontenera aplikacji i GOMAXPROCS procesu Go (metryka go_sched_gomaxprocs_threads); niezgodność
# z APP_CPUS = błąd przygotowania (kod 3: run_blocks.sh zatrzymuje wszystko), zanim k6 zacznie mierzyć.
APP_NANO_CPUS=$(srv "docker inspect -f '{{.HostConfig.NanoCpus}}' $CTR" 2>/dev/null || true)
APP_GOMAXPROCS=""
for _ in 1 2 3 4 5; do  # serwer metryk startuje w osobnej gorutynie, chwilę po porcie API
  APP_GOMAXPROCS=$(srv "curl -fsS --max-time 5 http://localhost:$MPORT/metrics" 2>/dev/null | awk '/^go_sched_gomaxprocs_threads /{print $2; exit}' || true)
  [ -n "$APP_GOMAXPROCS" ] && break; sleep 1
done
if [ "$APP_NANO_CPUS" != "$((APP_CPUS * 1000000000))" ] || [ "$APP_GOMAXPROCS" != "$APP_CPUS" ]; then
  echo "BŁĄD: kontener $CTR: NanoCpus=${APP_NANO_CPUS:-?}, GOMAXPROCS=${APP_GOMAXPROCS:-?}, oczekiwano APP_CPUS=$APP_CPUS" >&2
  srv "$DC --profile $IFACE down >/dev/null 2>&1 || true"
  exit 3
fi

# Próbkowanie zasobów po stronie serwera: docker stats aplikacji i bazy (~co 1 s) oraz vmstat całej maszyny serwera.
# setsid + przekierowania: pętle w tle odłączone od sesji ssh (inaczej ssh czekałby na ich wyjście).
srv_start_sampling() {
  srv "mkdir -p '$OUTDIR' && setsid loadtests/export_resources.sh start $CTR '${OUT}_resources.csv' </dev/null >/dev/null 2>&1 \
    && setsid loadtests/export_resources.sh start infra-postgres-1 '${OUT}_pg_resources.csv' </dev/null >/dev/null 2>&1 \
    && { setsid vmstat -t ${VMSTAT_INTERVAL:-5} > '${OUT}_hostcpu.txt' 2>/dev/null </dev/null & echo \$! > '${OUT}_hostcpu.txt.pid'; }"
}
srv_stop_sampling() {
  srv "loadtests/export_resources.sh stop $CTR '${OUT}_resources.csv'; loadtests/export_resources.sh stop infra-postgres-1 '${OUT}_pg_resources.csv'; \
    [ -f '${OUT}_hostcpu.txt.pid' ] && kill \$(cat '${OUT}_hostcpu.txt.pid') 2>/dev/null; rm -f '${OUT}_hostcpu.txt.pid'; true"
}

# Sprzątanie próbkowania przy każdym wyjściu (także Ctrl+C / kill), żeby nie zostawały pętle docker stats i vmstat.
# Przerwany przebieg nie zapisuje _meta.json, więc run_blocks.sh uzna go za niewykonany.
GEN_PID=""; SAMPLING=0
cleanup() {
  [ -n "$GEN_PID" ] && kill "$GEN_PID" 2>/dev/null
  [ "$SAMPLING" = 1 ] && srv_stop_sampling >/dev/null 2>&1
  true
}
trap cleanup EXIT
trap 'echo "przerwano: ${OUT}" >&2; exit 130' INT TERM

# 5-8: rozgrzewka/pomiar/wystygnięcie realizuje k6 (fazy zdefiniowane w skrypcie serii)
srv_start_sampling; SAMPLING=1
# CPU generatora (tylko w trybie dwóch maszyn; na jednej maszynie generator = host, patrz *_hostcpu.txt)
if [ -n "$SERVER" ]; then vmstat -t "${VMSTAT_INTERVAL:-5}" > "${OUT}_gencpu.txt" & GEN_PID=$!; fi
START=$(date -Iseconds)
# parametry scenariuszy przekazywane jawnie (nie polegamy na dziedziczeniu środowiska)
EXTRA=()
for v in MODE RAMP MAXRATE LEGIT_OP LEGIT_RATE ATTACK_RATE LEGIT_ONLY ATTACK_DUR RECOVER BG_RATE BIG_RATE SIZE VARIANT LEVEL; do
  [ -n "${!v:-}" ] && EXTRA+=(-e "$v=${!v}")
done
set +e
( cd loadtests && k6 run "${EXTRA[@]}" \
    -e IFACE="$IFACE" -e OP="$OP" -e RATE="$RATE" -e HOST="${TARGET}:${PORT}" \
    -e TLS="$TLS_ENABLED" -e AUTH="$AUTH_ENABLED" \
    -e WARMUP="$WARMUP" -e DURATION="$DURATION" -e COOLDOWN="$COOLDOWN" \
    --summary-export "../${OUT}.json" --out "csv=../${OUT}_points.csv.gz" "${SERIES_JS:-$SERIES}.js" > "../${OUT}_k6.log" 2>&1 )
K6RC=$?
set -e
END=$(date -Iseconds)
srv_stop_sampling; SAMPLING=0
[ -n "$GEN_PID" ] && kill "$GEN_PID" 2>/dev/null; GEN_PID=""
if [ -n "$SERVER" ]; then  # pliki z serwera pod tę samą ścieżkę względną
  ssh -o BatchMode=yes "$SERVER" "cd $SERVER_REPO && tar cf - '${OUT}_resources.csv' '${OUT}_pg_resources.csv' '${OUT}_hostcpu.txt'" | tar xf - \
    || echo "UWAGA: nie udało się skopiować plików zasobów z serwera (${OUT})" >&2
fi
# zajętość CPU (100 - id) z vmstat: średnia, maksimum, 90. percentyl próbek; pierwsza linia danych (średnia od startu) pominięta
cpu_stats() {
  [ -s "$1" ] || { echo "null null null"; return; }
  awk 'NR>3 && NF>=15 && $15 ~ /^[0-9]+$/ {print 100-$15}' "$1" | sort -n | awk '{v[NR]=$1; s+=$1}
    END {if (NR) {i=int(0.9*NR+0.999); if (i<1) i=1; printf "%.1f %d %d\n", s/NR, v[NR], v[i]} else print "null null null"}'
}
read -r HOSTCPU_MEAN HOSTCPU_MAX _ < <(cpu_stats "${OUT}_hostcpu.txt")
read -r GENCPU_MEAN GENCPU_MAX GENCPU_P90 < <(cpu_stats "${OUT}_gencpu.txt")

# 9-10: metadane i flagi zdarzeń (OOM, restart)
OOM=$(srv "$DC --profile $IFACE ps -q app-${IFACE} | xargs -r docker inspect -f '{{.State.OOMKilled}}'" 2>/dev/null || echo unknown)
RESTARTS=$(srv "$DC --profile $IFACE ps -q app-${IFACE} | xargs -r docker inspect -f '{{.RestartCount}}'" 2>/dev/null || echo unknown)
# commit: z git, a na maszynach w chmurze (kopia bez .git) z pliku .bench_commit (lib/runlib.sh)
bench_commit
cat > "${OUT}_meta.json" <<JSON
{"env":"${ENVNAME}","series":"${SERIES}","iface":"${IFACE}","op":"${OP}","tag":"${TAG}","config":"${CFG}","rep":${REP},"rate":${RATE},
 "flags":{"TLS":${TLS_ENABLED},"AUTH":${AUTH_ENABLED},"VALIDATION":${VALIDATION_ENABLED},"RATELIMIT":${RATELIMIT_ENABLED},"COMPLEXITY":${COMPLEXITY_ENABLED}},
 "params":{"WARMUP":"${WARMUP}","DURATION":"${DURATION}","COOLDOWN":"${COOLDOWN}","ATTACK_RATE":"${ATTACK_RATE:-}","LEGIT_RATE":"${LEGIT_RATE:-}","SIZE":"${SIZE:-}","VARIANT":"${VARIANT:-}","LEVEL":"${LEVEL:-}","LEGIT_ONLY":"${LEGIT_ONLY:-}","ATTACK_DUR":"${ATTACK_DUR:-}","RECOVER":"${RECOVER:-}","BG_RATE":"${BG_RATE:-}","BIG_RATE":"${BIG_RATE:-}","MODE":"${MODE:-}","RAMP":"${RAMP:-}","MAXRATE":"${MAXRATE:-}","LOAD_FRAC":"${LOAD_FRAC:-}","LEGIT_OP":"${LEGIT_OP:-}"},
 "commit":"${COMMIT}","dirty":"${DIRTY}","server":"${SERVER:-local}",
 "app_cpus":${APP_CPUS},"app_nano_cpus":${APP_NANO_CPUS},"app_gomaxprocs":${APP_GOMAXPROCS},"pg_cpus":${PG_CPUS:-3},
 "monitoring":${MONITORING},"host":"$(hostname)","start":"${START}","end":"${END}","k6_exit":${K6RC},"oom_killed":"${OOM}","restart_count":"${RESTARTS}",
 "host_cpu_busy_mean":${HOSTCPU_MEAN},"host_cpu_busy_max":${HOSTCPU_MAX},
 "gen_cpu_busy_mean":${GENCPU_MEAN},"gen_cpu_busy_max":${GENCPU_MAX},"gen_cpu_busy_p90":${GENCPU_P90}}
JSON

# log Postgresa z tego przebiegu (kontener powstaje od nowa w kroku 1, więc log obejmuje tylko ten przebieg)
srv "docker logs infra-postgres-1" > "${OUT}_pg.log" 2>&1 || true
srv "$DC --profile $IFACE down >/dev/null 2>&1 || true"
[ "$K6RC" -eq 0 ] || { echo "k6 zakończył się kodem $K6RC (przebieg: ${OUT})" >&2; exit "$K6RC"; }
echo "OK ${OUT}"
