#!/usr/bin/env bash
# run_blocks.sh [--max-hours H] [--pause S] [--dry-run] <blok> [<blok> ...]
#
# Uruchamia bloki przebiegów po kolei, w limicie czasu. Zasady:
# - przebieg gotowy = <wynik>_meta.json z "k6_exit":0 -> pomijany (wznawianie po Ctrl+C / restarcie: to samo polecenie);
# - przebieg, który nie zmieści się przed końcem limitu (szacunek = fazy k6 + OVERHEAD_S), nie jest zaczynany;
#   kolejne (krótsze) przebiegi są dalej sprawdzane;
# - błąd przebiegu nie przerywa całości (wyjątek: kod 3 = błąd przygotowania, np. wygasłe tokeny -> stop);
# - każdy blok ma osobny log results/blocks_logs/<blok>.log i status <blok>.tsv (dopisywane przy każdej sesji).
# - kod wyjścia: 0 = wszystkie przebiegi z poprawnym wynikiem; 1 = któryś bez poprawnego wyniku (BŁĄD, POMINIĘTY_CZAS,
#   PRZERWANY; kolejne bloki i tak wykonane); 2 = zła definicja; 3 = błąd przygotowania; 4 = bramka po gcp_smoke nie
#   przeszła (przebieg z błędem / bez _meta.json albo CPU generatora za wysokie) — kolejne bloki nie są uruchamiane.
#
# - przebieg zakłócony (analysis/check_run.py: w C0 osiągnięty RPS < 95% zadanego lub skok p95; przerwa w próbkach) jest
#   odkładany do <seria>/disturbed/ i powtarzany najwyżej MAX_RETRY razy (loadtests/lib/runlib.sh); --no-check wyłącza;
# - --reset-db: przed każdym blokiem z przebiegami do zrobienia baza od zera (loadtests/reset_db.sh);
# - --rates PLIK: punkty nasycenia SAT_* (domyślnie loadtests/rates.env; na GCP loadtests/rates_gcp.env).
#
# Bloki: smoke, smoke2, pilot_bcd, pilot_bcd2, d_rate_cal, variability, variability_extra, pilot_a2_rep2, a1_tls,
#        gcp_smoke, gcp_a1, gcp_a2, gcp_b, gcp_b_mini (GCP: infra/gcp/README.md; tryb dwóch maszyn przez SERVER=<IP serwera>)
# Przykład: loadtests/run_blocks.sh --max-hours 2.5 --pause 15 pilot_bcd
set -uo pipefail
cd "$(dirname "$0")/.."

MAX_HOURS=24; PAUSE=60; DRY=0; CHECK=1; RESET_DB=0; BLOCKS=()
RATES=${RATES:-loadtests/rates.env}
while [ $# -gt 0 ]; do
  case "$1" in
    --max-hours) MAX_HOURS=$2; shift 2 ;;
    --pause) PAUSE=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --no-check) CHECK=0; shift ;;
    --reset-db) RESET_DB=1; shift ;;
    --rates) RATES=$2; shift 2 ;;
    -h|--help) sed -n "2,/^[^#]/p" "$0" | sed "\$d"; exit 0 ;;
    *) BLOCKS+=("$1"); shift ;;
  esac
done
[ -f "$RATES" ] || { echo "brak pliku $RATES" >&2; exit 2; }
source "$RATES"
source loadtests/lib/runlib.sh
GCP_ENV=${GCP_ENV:-gcp}
GEN_CPU_LIMIT=${GEN_CPU_LIMIT:-60}  # gcp_smoke: 90. percentyl CPU generatora (vmstat co 5 s) musi być < tego progu
[ ${#BLOCKS[@]} -gt 0 ] || { echo "podaj co najmniej jeden blok (--help)" >&2; exit 2; }
OVERHEAD_S=${OVERHEAD_S:-30}
T0=$(date +%s)
DEADLINE=$(( T0 + $(awk -v h="$MAX_HOURS" 'BEGIN{printf "%d", h*3600}') ))
LOGDIR=results/blocks_logs; mkdir -p "$LOGDIR"

sat() { local v="SAT_${1^^}_${2}"; echo "${!v}"; }
pct() { echo $(( $1 * $2 / 100 )); }
frac_of() { awk -v s="$1" -v f="$2" 'BEGIN{printf "%d", s * f}'; }  # frac_of <SAT> <ułamek>: w dół do całości

# ---- definicje bloków: każdy przebieg = add <plik_wyniku_bez_rozszerzenia> <szacunek_s> <polecenie> ----
RUN_OUT=(); RUN_EST=(); RUN_CMD=()
# 4.: sufit rampy (ceil_mismatch -> park_ceiling); 5.: frakcja SAT (frac_conflict -> stop z kodem 3)
add() { RUN_OUT+=("$1"); RUN_EST+=("$2"); RUN_CMD+=("$3"); RUN_MAX+=("${4:-}"); RUN_FRAC+=("${5:-}"); }
RUN_EXPERIMENT=${RUN_EXPERIMENT:-loadtests/run_experiment.sh}  # inny skrypt tylko w testach (loadtests/tests/test_run_blocks.sh)
exp_cmd() { # env series iface op cfg rep rate [ZMIENNA=wartość ...] -> polecenie run_experiment.sh
  local e=$1 s=$2 i=$3 o=$4 c=$5 r=$6 rt=$7; shift 7
  echo "env $* $RUN_EXPERIMENT $e $s $i $o $c $r $rt"
}

define_block() {
  RUN_OUT=(); RUN_EST=(); RUN_CMD=(); RUN_MAX=(); RUN_FRAC=()
  case "$1" in
    smoke) # test działania run_blocks.sh: 2 krótkie przebiegi
      local T="WARMUP=10s DURATION=30s COOLDOWN=5s MODE=const"
      add results/blocks_smoke/seria_a/rest_O1_C0_1 $((45 + OVERHEAD_S)) "$(exp_cmd blocks_smoke seria_a rest O1 C0 1 200 $T)"
      add results/blocks_smoke/seria_a/grpc_O1_C5_1 $((45 + OVERHEAD_S)) "$(exp_cmd blocks_smoke seria_a grpc O1 C5 1 200 $T)" ;;

    pilot_bcd) # test działania serii B, C, D: po 1 przebiegu, krótkie czasy, C0 (bez ochrony) i konfiguracja z mechanizmem
      local i c
      for i in rest graphql grpc; do  # B: legalni 30% SAT O1 + napastnik 1000 RPS (jeden token); C4 = rate limit
        for c in C0 C4; do
          add "results/pilot_bcd/seria_b/${i}_O1_atk1000_${c}_1" $((30 + 60 + 30 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd seria_b "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" TAG=O1_atk1000 LEGIT_RATE="$(pct "$(sat "$i" O1)" 30)" ATTACK_RATE=1000 LEGIT_ONLY=30 ATTACK_DUR=60 RECOVER=30)"
        done
      done
      local T="WARMUP=20s DURATION=60s COOLDOWN=10s"
      for i in rest graphql grpc; do  # C: ładunek 100 KB (> limit 64 KiB), 20/s + tło O1 30% SAT; C5 = limity
        for c in C0 C5; do
          add "results/pilot_bcd/seria_c/${i}_s102400_${c}_1" $((90 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd seria_c "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" $T TAG=s102400 SIZE=102400 BG_RATE="$(pct "$(sat "$i" O1)" 30)")"
        done
      done
      local spec v lvl var
      for spec in graphql:depth:10 graphql:alias:50 graphql:limit:50 rest:json:64 rest:array:10000 grpc:array:10000; do
        IFS=: read -r i var lvl <<<"$spec"; v=$var; [ "$v" = json ] && v=depth
        for c in C0 C5; do  # D: najwyższy poziom każdego wariantu, 10/s + tło O1 30% SAT
          add "results/pilot_bcd/seria_d/${i}_${var}${lvl}_${c}_1" $((90 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd seria_d "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" $T TAG="${var}${lvl}" VARIANT="$v" LEVEL="$lvl" BG_RATE="$(pct "$(sat "$i" O1)" 30)")"
        done
      done ;;

    smoke2) # test dymny poprawek P1-P4 (19.11): po 1 krótkim przebiegu C i D
      local T="WARMUP=10s DURATION=20s COOLDOWN=5s"
      add results/blocks_smoke2/seria_d/graphql_limit50_C0_1 $((35 + OVERHEAD_S)) "$(exp_cmd blocks_smoke2 seria_d graphql O1 C0 1 100 $T TAG=limit50 VARIANT=limit LEVEL=50 BG_RATE=100)"
      add results/blocks_smoke2/seria_c/rest_s102400_C5_1 $((35 + OVERHEAD_S)) "$(exp_cmd blocks_smoke2 seria_c rest O1 C5 1 100 $T TAG=s102400 SIZE=102400 BG_RATE=100)"
      add results/blocks_smoke2/seria_c/grpc_s102400_C5_1 $((35 + OVERHEAD_S)) "$(exp_cmd blocks_smoke2 seria_c grpc O1 C5 1 100 $T TAG=s102400 SIZE=102400 BG_RATE=100)"
      add results/blocks_smoke2/seria_d/rest_array2000_C5_1 $((35 + OVERHEAD_S)) "$(exp_cmd blocks_smoke2 seria_d rest O1 C5 1 100 $T TAG=array2000 VARIANT=array LEVEL=2000 BG_RATE=100)"
      add results/blocks_smoke2/seria_d/grpc_array2000_C5_1 $((35 + OVERHEAD_S)) "$(exp_cmd blocks_smoke2 seria_d grpc O1 C5 1 100 $T TAG=array2000 VARIANT=array LEVEL=2000 BG_RATE=100)" ;;

    pilot_bcd2) # ponowny pilotaż B, C, D po poprawkach P1-P4 (osobny katalog, żeby nie pominąć jako gotowe)
      local i c
      for i in rest graphql grpc; do
        for c in C0 C4; do
          add "results/pilot_bcd2/seria_b/${i}_O1_atk1000_${c}_1" $((30 + 60 + 30 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd2 seria_b "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" TAG=O1_atk1000 LEGIT_RATE="$(pct "$(sat "$i" O1)" 30)" ATTACK_RATE=1000 LEGIT_ONLY=30 ATTACK_DUR=60 RECOVER=30)"
        done
      done
      local T="WARMUP=20s DURATION=60s COOLDOWN=10s"
      for i in rest graphql grpc; do
        for c in C0 C5; do
          add "results/pilot_bcd2/seria_c/${i}_s102400_${c}_1" $((90 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd2 seria_c "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" $T TAG=s102400 SIZE=102400 BG_RATE="$(pct "$(sat "$i" O1)" 30)")"
        done
      done
      local spec v lvl var atk
      for spec in graphql:depth:10 graphql:alias:50 graphql:limit:50 rest:json:64 rest:array:2000 grpc:array:2000; do
        IFS=: read -r i var lvl <<<"$spec"; v=$var; [ "$v" = json ] && v=depth
        atk=10; [ "$i" = graphql ] && atk=${ATTACK_RATE_D_GRAPHQL:-10}
        for c in C0 C5; do
          add "results/pilot_bcd2/seria_d/${i}_${var}${lvl}_${c}_1" $((90 + OVERHEAD_S)) \
            "$(exp_cmd pilot_bcd2 seria_d "$i" O1 "$c" 1 "$(pct "$(sat "$i" O1)" 30)" $T TAG="${var}${lvl}" VARIANT="$v" LEVEL="$lvl" ATTACK_RATE="$atk" BG_RATE="$(pct "$(sat "$i" O1)" 30)")"
        done
      done ;;

    d_rate_cal) # P2: siła ataku GraphQL w serii D; C0, najwyższy poziom każdego wariantu, 10/50/100/200 zapytań/s
      local var lvl r T="WARMUP=20s DURATION=60s COOLDOWN=10s" bg; bg=$(pct "$SAT_GRAPHQL_O1" 30)
      for r in 10 50 100 200; do for spec in depth:10 alias:50 limit:50; do
        IFS=: read -r var lvl <<<"$spec"
        add "results/pilot_drate/seria_d/graphql_${var}${lvl}_r${r}_C0_1" $((90 + OVERHEAD_S)) \
          "$(exp_cmd pilot_drate seria_d graphql O1 C0 1 "$bg" $T TAG="${var}${lvl}_r${r}" VARIANT="$var" LEVEL="$lvl" ATTACK_RATE="$r" BG_RATE="$bg")"
      done; done ;;

    variability|variability_extra) # zmienność: REST O1 C0, stały ruch 70% SAT, jak pilotaż A2
      local r reps; [ "$1" = variability ] && reps="1 2 3 4 5" || reps="6 7 8 9 10"
      for r in $reps; do
        add "results/pilot_var/seria_a/rest_O1_C0_${r}" $((180 + OVERHEAD_S)) \
          "$(exp_cmd pilot_var seria_a rest O1 C0 "$r" "$(pct "$SAT_REST_O1" 70)" WARMUP=30s DURATION=120s COOLDOWN=30s MODE=const)"
      done ;;

    pilot_a2_rep2) # drugie powtórzenie pilotażu A2, kolejność losowana z innym ziarnem, zapisana w results/pilot/order_rep2.txt
      local ord=results/pilot/order_rep2.txt n i c
      [ -s "$ord" ] || python3 -I -c "
import random
runs=[(i,c) for i in ('rest','graphql','grpc') for c in ('C0','C2','C4','C5')]
random.Random(20261120).shuffle(runs)
print('# seed=20261120; kolejność: nr iface cfg')
for n,(i,c) in enumerate(runs,1): print(n,i,c)" > "$ord"
      while read -r n i c; do
        add "results/pilot/seria_a/${i}_O1_${c}_2" $((180 + OVERHEAD_S)) \
          "$(exp_cmd pilot seria_a "$i" O1 "$c" 2 "$(pct "$(sat "$i" O1)" 70)" WARMUP=30s DURATION=120s COOLDOWN=30s MODE=const)"
      done < <(grep -v '^#' "$ord") ;;

    a1_tls) # kalibracja A1 z TLS + JWT (C2), kolejność jak w A1 C0: rep -> op -> iface
      local r o i dur
      for r in 1 2 3; do for o in O1 O3; do for i in rest graphql grpc; do
        [ "$o" = O1 ] && dur=720 || dur=360
        add "results/local_db3cpu/seria_a/${i}_${o}_ramp_C2_${r}" $((dur + OVERHEAD_S)) \
          "env CFG=C2 IFACES=$i OPS=$o REPS=$r PAUSE=0 loadtests/run_a1_calibration.sh local_db3cpu"
      done; done; done ;;

    # ---------------- GCP (dwie maszyny: generator + serwer; SERVER=<IP wewnętrzny serwera>) ----------------
    gcp_smoke) # działanie środowiska: 3 interfejsy w C5 (TLS, JWT, walidacja, limity), krótko, 200 RPS;
      # obciążenie generatora przy REALNYM tempie pomiarów (nie przy suficie rampy, przy którym przeciążony serwer
      # i rosnąca liczba VU zawyżały CPU generatora: REST O1 C2 przy 12 000 RPS dał p90 72%, 3 XII):
      #  - REST O1 C2 przy GEN_FRAC (domyślnie A2_FRAC = 0.5) x SAT_REST_O1: najwyższe tempo A2 z TLS po stronie k6;
      #  - gRPC O3 C2 przy GEN_FRAC x SAT_GRPC_O3;
      #  - seria B w C5 przez GEN_B_IFACE (domyślnie grpc): legalni 30% SAT_<IFACE>_<B_LEGIT_OP> + napastnik
      #    ATTACK_RATE_B (6000/s, jeden token, w C4/C5 prawie same 429 przez TLS) przez 50 s. Koszt generatora to głównie
      #    TLS x zrealizowane RPS (A1 C2, faza zdrowa: REST ~4%, GraphQL ~4%, gRPC 5-6,5% maszyny na 1000 RPS), więc gRPC
      #    w C4/C5 jest najcięższym dla generatora przypadkiem serii B (~7200 RPS -> ~45%).
      # Bez punktów nasycenia w $RATES (przed A1): sufity ramp A1 (A1_O1_MAX, A1_O3_MAX). GEN_TEST_RATE / GEN_TEST_RATE_O3
      # wymuszają tempo. Po bloku bramka: 90. percentyl CPU generatora < GEN_CPU_LIMIT% we wszystkich przebiegach, inaczej stop.
      local e=${GCP_ENV}_smoke i c gf=${GEN_FRAC:-${A2_FRAC:-0.5}} gr gr3 lr atk=${ATTACK_RATE_B:-6000} lop=${B_LEGIT_OP:-O3} bi=${GEN_B_IFACE:-grpc}
      if [[ "${SAT_REST_O1:-}" =~ ^[0-9]+$ ]] && [[ "${SAT_GRPC_O3:-}" =~ ^[0-9]+$ ]]; then
        gr=$(frac_of "$SAT_REST_O1" "$gf"); gr3=$(frac_of "$SAT_GRPC_O3" "$gf")
      else gr=${A1_O1_MAX:-12000}; gr3=${A1_O3_MAX:-6000}; fi
      gr=${GEN_TEST_RATE:-$gr}; gr3=${GEN_TEST_RATE_O3:-$gr3}
      [[ " rest graphql grpc " == *" $bi "* ]] || { echo "GEN_B_IFACE: nieznany interfejs $bi" >&2; return 1; }
      lr=$(pct "$(sat "$bi" "$lop")" 30); [[ "$lr" =~ ^[1-9][0-9]*$ ]] || lr=200
      for i in rest graphql grpc; do
        add "results/$e/seria_a/${i}_O1_C5_1" $((45 + OVERHEAD_S)) "$(exp_cmd "$e" seria_a "$i" O1 C5 1 200 WARMUP=10s DURATION=30s COOLDOWN=5s MODE=const)"
      done
      add "results/$e/seria_a/rest_O1gen_C2_1" $((75 + OVERHEAD_S)) \
        "$(exp_cmd "$e" seria_a rest O1 C2 1 "$gr" WARMUP=10s DURATION=60s COOLDOWN=5s MODE=const TAG=O1gen)"
      add "results/$e/seria_a/grpc_O3gen_C2_1" $((75 + OVERHEAD_S)) \
        "$(exp_cmd "$e" seria_a grpc O3 C2 1 "$gr3" WARMUP=10s DURATION=60s COOLDOWN=5s MODE=const TAG=O3gen)"
      add "results/$e/seria_b/${bi}_O3gen_atk${atk}_C5_1" $((70 + OVERHEAD_S)) \
        "$(exp_cmd "$e" seria_b "$bi" O3 C5 1 "$lr" TAG="O3gen_atk${atk}" LEGIT_OP="$lop" LEGIT_RATE="$lr" ATTACK_RATE="$atk" LEGIT_ONLY=10 ATTACK_DUR=50 RECOVER=10)" ;;

    gcp_a1) # A1 na GCP: nachylenie jak lokalnie (~667 RPS/min): O1 do A1_O1_MAX (12000) w A1_O1_RAMP (18m; lokalnie
      # 8000/12m — na osobnym generatorze aplikacja może przenieść więcej), REST O1 do A1_REST_O1_MAX (18000) w
      # A1_REST_O1_RAMP (27m; dogrywka 3 XII: REST O1 z 1 CPU nie nasycił się do 12000), O3 do A1_O3_MAX (6000) w
      # A1_O3_RAMP (9m; było 4000/6m: REST O3 przy 2 CPU zużywał ~1 rdzeń przy 3940 RPS, więc przy APP_CPUS=1 nasyciłby
      # się na suficie); A1_CFGS (C0 C2; C5 = utrata przepustowości przy pełnym zestawie zabezpieczeń), 2 powtórzenia;
      # kolejność powt. -> konfiguracja -> operacja -> interfejs.
      # Dogrywka części kombinacji: A1_IFACES (rest graphql grpc), A1_OPS (O1 O3), A1_CFGS, np. same rampy C5.
      # Gotowe rampy z innym sufitem (params.MAXRATE) trafiają przed blokiem do seria_a/ceiling<N>k/ (park_ceiling).
      local e=$GCP_ENV r c o i max ramp
      for r in 1 2; do for c in ${A1_CFGS:-C0 C2}; do for o in ${A1_OPS:-O1 O3}; do for i in ${A1_IFACES:-rest graphql grpc}; do
        [[ "$c" =~ ^C[0-5]$ ]] || { echo "A1_CFGS: nieznana konfiguracja $c" >&2; return 1; }
        if [ "$o" = O3 ]; then max=${A1_O3_MAX:-6000}; ramp=${A1_O3_RAMP:-9m}
        elif [ "$i" = rest ]; then max=${A1_REST_O1_MAX:-18000}; ramp=${A1_REST_O1_RAMP:-27m}
        else max=${A1_O1_MAX:-12000}; ramp=${A1_O1_RAMP:-18m}; fi
        [[ "$ramp" =~ ^[0-9]+m$ ]] || { echo "A1_*_RAMP podawaj w minutach (np. 12m)" >&2; return 1; }
        add "results/$e/seria_a/${i}_${o}_ramp_${c}_${r}" $(( ${ramp%m} * 60 + OVERHEAD_S )) \
          "$(exp_cmd "$e" seria_a "$i" "$o" "$c" "$r" 100 MODE=ramp RAMP="$ramp" MAXRATE="$max" WARMUP=0s DURATION=1s COOLDOWN=0s TAG="${o}_ramp")" "$max"
      done; done; done; done ;;

    gcp_a2) # A2 na GCP (jakość docelowa): A2_FRAC (domyślnie 0.5) x SAT (z $RATES, czyli A1 na GCP; frakcja zapisana
      # w _meta.json jako params.LOAD_FRAC), A2_CFGS (C0 C1 C2 C3 C4 C5), 3 interfejsy x O1/O3 x A2_REPS (5);
      # fazy 30 s + A2_DURATION (300 s) + 30 s. Dlaczego 50%, a nie 70% jak w pilotażu: infra/gcp/README.md.
      # Kolejność losowana w obrębie powtórzenia (ziarno 20261204), zapisana w results/<env>/order_a2_<cfg>_r<N>.txt.
      # A2_ONLY_REPS="1 2" ogranicza blok do wybranych powtórzeń (podział na sesje < 12 h; kolejność z tego samego pliku).
      need_sat || return 1
      local e=$GCP_ENV cfgs=${A2_CFGS:-C0 C1 C2 C3 C4 C5} reps=${A2_REPS:-5} dur=${A2_DURATION:-300s} only=${A2_ONLY_REPS:-} ord n r i o c
      local frac=${A2_FRAC:-0.5}
      [[ "$dur" =~ ^[0-9]+s$ ]] || { echo "A2_DURATION podawaj w sekundach (np. 180s)" >&2; return 1; }
      [[ "$frac" =~ ^0\.[0-9]+$ ]] || { echo "A2_FRAC podawaj jako ułamek 0.x (np. 0.5)" >&2; return 1; }
      ord="results/$e/order_a2_${cfgs// /}_r${reps}.txt"; mkdir -p "results/$e"
      [ -s "$ord" ] || python3 -I -c "
import random, sys
cfgs, reps = sys.argv[1].split(), int(sys.argv[2])
rng = random.Random(20261204)
print('# seed=20261204; kolejność losowana w obrębie powtórzenia: nr rep iface op cfg')
n = 0
for r in range(1, reps + 1):
    runs = [(i, o, c) for i in ('rest', 'graphql', 'grpc') for o in ('O1', 'O3') for c in cfgs]
    rng.shuffle(runs)
    for i, o, c in runs:
        n += 1; print(n, r, i, o, c)" "$cfgs" "$reps" > "$ord"
      while read -r n r i o c; do
        [ -z "$only" ] || [[ " $only " == *" $r "* ]] || continue
        add "results/$e/seria_a/${i}_${o}_${c}_${r}" $((60 + ${dur%s} + OVERHEAD_S)) \
          "$(exp_cmd "$e" seria_a "$i" "$o" "$c" "$r" "$(frac_of "$(sat "$i" "$o")" "$frac")" WARMUP=30s DURATION="$dur" COOLDOWN=30s MODE=const LOAD_FRAC="$frac")" \
          "" "$frac"
      done < <(grep -v '^#' "$ord") ;;

    gcp_b|gcp_b_mini) # seria B, "ten sam napastnik": stałe tempo ataku ciężkim zapytaniem B_OP (O3) dla wszystkich
      # interfejsów, B_ATTACK_RATES (domyślnie ATTACK_RATE_B = 6000/s; drugi poziom: --set B_ATTACK_RATES="6000 3000"),
      # jeden token napastnika; legalni = 30% SAT danego interfejsu dla B_LEGIT_OP (domyślnie O3, jak napastnik), wiele
      # tokenów; C0/C4/C5 (B_CFGS); oś przed/atak/po: B_LEGIT_ONLY/B_ATTACK_DUR/B_RECOVER.
      # gcp_b: 120/300/180 s, B_REPS (3) powtórzenia, wyniki results/<env>/seria_b.
      # gcp_b_mini (pilotaż): 60/120/90 s, 1 powtórzenie, osobny katalog results/<env>_bmini/seria_b (nie liczy się jako
      #   gotowy przebieg pełnej serii). Kolejność: powt. -> tempo ataku -> interfejs -> konfiguracja.
      need_sat || return 1
      local e=$GCP_ENV op=${B_OP:-O3} lop=${B_LEGIT_OP:-O3} cfgs=${B_CFGS:-C0 C4 C5} rates=${B_ATTACK_RATES:-${ATTACK_RATE_B:-6000}}
      local lo ad rc reps r a i c lr
      if [ "$1" = gcp_b_mini ]; then e=${GCP_ENV}_bmini; lo=${B_LEGIT_ONLY:-60}; ad=${B_ATTACK_DUR:-120}; rc=${B_RECOVER:-90}; reps=${B_REPS:-1}
      else lo=${B_LEGIT_ONLY:-120}; ad=${B_ATTACK_DUR:-300}; rc=${B_RECOVER:-180}; reps=${B_REPS:-3}; fi
      for r in $(seq "$reps"); do for a in $rates; do for i in rest graphql grpc; do for c in $cfgs; do
        [[ "$a" =~ ^[1-9][0-9]*$ ]] || { echo "B_ATTACK_RATES: zła wartość $a" >&2; return 1; }
        lr=$(pct "$(sat "$i" "$lop")" 30)
        add "results/$e/seria_b/${i}_${op}_atk${a}_${c}_${r}" $((lo + ad + rc + OVERHEAD_S)) \
          "$(exp_cmd "$e" seria_b "$i" "$op" "$c" "$r" "$lr" TAG="${op}_atk${a}" LEGIT_OP="$lop" LEGIT_RATE="$lr" ATTACK_RATE="$a" LEGIT_ONLY="$lo" ATTACK_DUR="$ad" RECOVER="$rc")"
      done; done; done; done ;;

    *) echo "nieznany blok: $1" >&2; return 1 ;;
  esac
}

need_sat() { # wszystkie SAT_<IFACE>_<OP> ustawione w $RATES (A2 i B na GCP wymagają kalibracji A1 na GCP)
  local i o v miss=""
  for i in REST GRAPHQL GRPC; do for o in O1 O3; do v="SAT_${i}_${o}"; [[ "${!v:-}" =~ ^[0-9]+$ ]] || miss+=" $v"; done; done
  [ -z "$miss" ] && return 0
  echo "brak punktów nasycenia w $RATES:$miss (najpierw gcp_a1, potem loadtests/make_rates.sh)" >&2; return 1
}

block_check() { # czy sprawdzać zakłócenia w bloku (gcp_smoke celowo przeciąża serwer, więc spadek RPS nie jest zakłóceniem)
  [ "$CHECK" = 1 ] && [ "$1" != gcp_smoke ]
}

gate_gencpu() { # bramka po gcp_smoke: 90. percentyl CPU generatora < GEN_CPU_LIMIT we wszystkich przebiegach bloku
  local k m p bad=0
  for k in "${!RUN_OUT[@]}"; do
    m="${RUN_OUT[$k]}_meta.json"
    if [ ! -f "$m" ]; then printf "   CPU generatora %-45s brak _meta.json\n" "${RUN_OUT[$k]#results/}"; bad=1; continue; fi
    p=$(jq -r '.gen_cpu_busy_p90 // "null"' "$m")
    printf "   CPU generatora %-45s p90=%s%% max=%s%%\n" "${RUN_OUT[$k]#results/}" "$p" "$(jq -r '.gen_cpu_busy_max // "null"' "$m")"
    if [ "$p" = null ] || (( p >= GEN_CPU_LIMIT )); then bad=1; fi
  done
  return $bad
}

# done_run, cpu_conflict: lib/runlib.sh
ready() { # ready <k>: przebieg gotowy (done_run) i, dla rampy, z bieżącym sufitem
  done_run "${RUN_OUT[$1]}" && ! { [ -n "${RUN_MAX[$1]}" ] && ceil_mismatch "${RUN_OUT[$1]}" "${RUN_MAX[$1]}"; }
}

gate_appcpu() { # bramka po gcp_smoke: kontener aplikacji z limitem APP_CPUS i GOMAXPROCS = APP_CPUS w każdym przebiegu
  local k m want=${APP_CPUS:-2} bad=0 v
  for k in "${!RUN_OUT[@]}"; do
    m="${RUN_OUT[$k]}_meta.json"; [ -f "$m" ] || { bad=1; continue; }
    v=$(jq -r '"\(.app_cpus // "null") \(.app_nano_cpus // "null") \(.app_gomaxprocs // "null")"' "$m")
    printf "   CPU aplikacji %-46s app_cpus/NanoCpus/GOMAXPROCS = %s\n" "${RUN_OUT[$k]#results/}" "$v"
    [ "$v" = "$want $((want * 1000000000)) $want" ] || bad=1
  done
  return $bad
}

gate_complete() { # bramka po gcp_smoke: każdy przebieg bloku zakończony OK (w tej sesji) i z _meta.json z k6_exit 0
  local k bad=0 b
  for b in "${BAD[@]}"; do echo "   nieudany: $b"; bad=1; done
  for k in "${!RUN_OUT[@]}"; do
    done_run "${RUN_OUT[$k]}" || { echo "   brak _meta.json z k6_exit 0: ${RUN_OUT[$k]#results/}"; bad=1; }
  done
  return $bad
}
fmt_t() { date -d "@$1" '+%F %T'; }

STOP=0; BAD_ALL=0; BAD=()
trap 'echo "przerwano (Ctrl+C) — wznowienie: to samo polecenie" >&2; STOP=1' INT TERM

echo "start $(fmt_t "$T0"), limit ${MAX_HOURS} h (do $(fmt_t "$DEADLINE")), pauza ${PAUSE} s, bloki: ${BLOCKS[*]}"
for B in "${BLOCKS[@]}"; do
  define_block "$B" || exit 2
  LOG=$LOGDIR/$B.log; ST=$LOGDIR/$B.tsv
  total=0; todo=0; BAD=()
  conflicts=(); for k in "${!RUN_OUT[@]}"; do cpu_conflict "${RUN_OUT[$k]}" && conflicts+=("${RUN_OUT[$k]#results/}"); done
  fconf=(); for k in "${!RUN_OUT[@]}"; do [ -n "${RUN_FRAC[k]}" ] && frac_conflict "${RUN_OUT[$k]}" "${RUN_FRAC[k]}" && fconf+=("${RUN_OUT[$k]#results/}"); done
  if [ ${#fconf[@]} -gt 0 ]; then
    echo "BŁĄD: ${#fconf[@]} gotowych przebiegów bloku $B ma inną frakcję SAT (params.LOAD_FRAC) niż ${RUN_FRAC[0]}" >&2
    echo "      (zostałyby pominięte jako gotowe); odsuń je, np. mv results/<env>/seria_a results/<env>/seria_a_frac<x>:" >&2
    printf "      %s\n" "${fconf[@]:0:5}" >&2
    RC_ALL=3; break
  fi
  if [ ${#conflicts[@]} -gt 0 ]; then
    echo "BŁĄD: ${#conflicts[@]} gotowych przebiegów bloku $B ma inny limit CPU aplikacji niż APP_CPUS=${APP_CPUS:-2}" >&2
    echo "      (zostałyby pominięte jako gotowe); odsuń je, np. mv results/<env> results/<env>_app<n>cpu:" >&2
    printf "      %s\n" "${conflicts[@]:0:5}" >&2
    RC_ALL=3; break
  fi
  # rampy z innym sufitem niż bieżący: poza katalog serii (w --dry-run tylko informacja; liczone jako do zrobienia)
  for k in "${!RUN_OUT[@]}"; do
    [ -n "${RUN_MAX[k]}" ] && ceil_mismatch "${RUN_OUT[$k]}" "${RUN_MAX[k]}" || continue
    if [ "$DRY" = 1 ]; then echo "   inny sufit niż ${RUN_MAX[k]}, do przeniesienia do ceiling*/: ${RUN_OUT[$k]#results/}"
    elif ! park_ceiling "${RUN_OUT[$k]}" | tee -a "$LOG"; then RC_ALL=3; break 2
    fi
  done
  for k in "${!RUN_OUT[@]}"; do ready "$k" || { total=$((total + RUN_EST[k])); todo=$((todo + 1)); }; done
  msg="== blok $B: ${#RUN_OUT[@]} przebiegów, do zrobienia $todo, szacunek $((total / 60)) min"
  echo "$msg"
  if [ "$DRY" = 1 ]; then
    for k in "${!RUN_OUT[@]}"; do
      ready "$k" && s=gotowy || s="$((RUN_EST[k]))s"
      printf "   %-60s %s\n" "${RUN_OUT[$k]#results/}" "$s"
    done
    continue
  fi
  [ -s "$ST" ] || printf "czas\tprzebieg\tstatus\tkod\tczas_s\tszac_s\n" > "$ST"
  echo "$(date '+%F %T') sesja start (limit do $(fmt_t "$DEADLINE")) $msg" >> "$LOG"
  if [ "$RESET_DB" = 1 ] && [ "$todo" -gt 0 ]; then
    if ! loadtests/reset_db.sh 2>&1 | tee -a "$LOG"; then
      echo "reset bazy nie powiódł się — zatrzymuję wszystko" | tee -a "$LOG"; RC_ALL=3; break
    fi
  fi
  for k in "${!RUN_OUT[@]}"; do
    [ "$STOP" = 1 ] && break 2
    out=${RUN_OUT[$k]}; est=${RUN_EST[$k]}; name=${out#results/}
    if done_run "$out"; then continue; fi
    try=0; status=""; rc=0
    while :; do
      now=$(date +%s)
      if (( now + est > DEADLINE )); then
        echo "$(date '+%F %T') POMINIĘTY (nie zmieści się: szac. ${est}s, zostało $((DEADLINE - now))s) $name" | tee -a "$LOG"
        printf "%s\t%s\tPOMINIĘTY_CZAS\t-\t-\t%s\n" "$(date -Iseconds)" "$name" "$est" >> "$ST"
        status=POMINIĘTY_CZAS; break
      fi
      echo "$(date '+%F %T') START $name (szac. ${est}s)$( ((try)) && echo " ponowienie $try/$MAX_RETRY")" | tee -a "$LOG"
      t=$(date +%s)
      bash -c "${RUN_CMD[$k]}" >> "$LOG" 2>&1
      rc=$?
      dt=$(( $(date +%s) - t ))
      if [ "$rc" = 0 ] && done_run "$out"; then status=OK; elif [ "$rc" = 130 ] || [ "$STOP" = 1 ]; then status=PRZERWANY; else status=BŁĄD; fi
      if [ "$status" = OK ] && block_check "$B"; then
        check_disturbed "$out" >> "$LOG" 2>&1; crc=$?
        if [ "$crc" = 4 ]; then
          if (( try < MAX_RETRY )) && (( $(date +%s) + PAUSE + est <= DEADLINE )); then
            status=ZAKŁÓCONY_PONAWIAM
          else
            status=OK_ZAKŁÓCONY  # zostaje z flagą w _check.json
          fi
        fi
      fi
      echo "$(date '+%F %T') $status (kod $rc, ${dt}s) $name" | tee -a "$LOG"
      printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$(date -Iseconds)" "$name" "$status" "$rc" "$dt" "$est" >> "$ST"
      if [ "$status" = ZAKŁÓCONY_PONAWIAM ]; then
        try=$((try + 1)); park_run "$out" "$try"
        echo "$(date -Iseconds) ZAKŁÓCONY, ponawiam (próba $try/${MAX_RETRY}): $out" >> "$(dirname "$out")/../disturbed.txt"
        sleep "$PAUSE" & wait $!
        [ "$STOP" = 1 ] && break 3
        continue
      fi
      [ "$status" = OK_ZAKŁÓCONY ] && echo "$(date -Iseconds) ZAKŁÓCONY, zostaje z flagą: $out" >> "$(dirname "$out")/../disturbed.txt"
      break
    done
    case "${status:-}" in OK|OK_ZAKŁÓCONY) ;; *) BAD+=("$name: ${status:-?} (kod ${rc:-?})"); BAD_ALL=$((BAD_ALL + 1)) ;; esac
    [ "${status:-}" = PRZERWANY ] && break 2
    if [ "${rc:-0}" = 3 ]; then echo "kod 3 = błąd przygotowania (np. tokeny, ssh) — zatrzymuję wszystko" | tee -a "$LOG"; RC_ALL=3; break 2; fi
    [ "$STOP" = 1 ] && break 2
    sleep "$PAUSE" & wait $!
  done
  echo "$(date '+%F %T') sesja koniec bloku $B" >> "$LOG"
  if [ "$B" = gcp_smoke ]; then
    if gate_complete | tee -a "$LOG"; [ "${PIPESTATUS[0]}" != 0 ]; then
      echo "bramka smoke: NIE (przebieg z błędem albo bez _meta.json) — zatrzymuję kolejne bloki" | tee -a "$LOG"; RC_ALL=4; break
    fi
    echo "bramka smoke: OK (wszystkie przebiegi z _meta.json, k6_exit 0)" | tee -a "$LOG"
    if gate_appcpu | tee -a "$LOG"; [ "${PIPESTATUS[0]}" != 0 ]; then
      echo "bramka CPU aplikacji: NIE (oczekiwano APP_CPUS=${APP_CPUS:-2}, GOMAXPROCS=${APP_CPUS:-2}) — zatrzymuję kolejne bloki" | tee -a "$LOG"; RC_ALL=4; break
    fi
    echo "bramka CPU aplikacji: OK (${APP_CPUS:-2} CPU, GOMAXPROCS ${APP_CPUS:-2})" | tee -a "$LOG"
    if gate_gencpu | tee -a "$LOG"; [ "${PIPESTATUS[0]}" = 0 ]; then
      echo "bramka CPU generatora: OK (p90 < ${GEN_CPU_LIMIT}%)" | tee -a "$LOG"
    else
      echo "bramka CPU generatora: NIE (p90 >= ${GEN_CPU_LIMIT}% albo brak danych) — zatrzymuję kolejne bloki" | tee -a "$LOG"; RC_ALL=4; break
    fi
  fi
done
echo "koniec $(date '+%F %T')"
# nieudane przebiegi (BŁĄD, POMINIĘTY_CZAS, PRZERWANY) nie przerywają kolejnych bloków, ale kod wyjścia != 0
if [ "$BAD_ALL" -gt 0 ]; then
  echo "UWAGA: $BAD_ALL przebiegów bez poprawnego wyniku (szczegóły w results/blocks_logs/<blok>.tsv)" >&2
  [ "${RC_ALL:-0}" = 0 ] && RC_ALL=1
fi
exit "${RC_ALL:-0}"
