# Środowisko pomiarowe GCP

> **Nic z tego katalogu nie zostało uruchomione w chmurze.** `gcp_up.sh` tworzy płatne zasoby, a `gcp_run.sh` włącza
> maszyny. Uruchamiać dopiero po akceptacji. Na laptopie nie ma jeszcze `gcloud` ani `terraform` (stan 1.12.2026).

## 1. Założenia i decyzje

- **Terraform, a nie skrypty `gcloud`, do tworzenia zasobów.** Stan zapisany w `terraform.tfstate` sprawia, że
  `terraform destroy` usuwa dokładnie to, co powstało (sieć, zapora, konto usługi, kubełek, budżet, 2 maszyny),
  a `plan` pokazuje zmiany przed ich wprowadzeniem. `gcloud` służy do codziennej pracy (start, ssh, stop, status) i jako
  zabezpieczenie w `gcp_teardown.sh`. Tak samo jest w `infra/aws/`.
- **Płacę za CPU tylko w czasie testów.** Maszyny są typu SPOT (przerwanie = STOP, dysk zostaje). Po instalacji same się
  wyłączają. `gcp_run.sh` je włącza, a kontroler na generatorze wyłącza obie na końcu, także po błędzie. Dodatkowe
  zabezpieczenia: `max-run-duration` 12 h z akcją STOP, skrypt zamknięcia generatora (zatrzymuje serwer), strażnik
  bezczynności w cronie na obu maszynach. Wyłączona maszyna kosztuje tylko dysk: 2 × 30 GB ≈ 0,80 zł/dobę.
- **Sterowanie z generatora.** Laptop tylko uruchamia sesję (`gcp_run.sh`) i potem może spać. Wyniki trafiają do
  kubełka GCS (co 15 min i na końcu), skąd `gcp_fetch.sh` pobiera je nawet przy wyłączonych maszynach.
- **Osobna sieć VPC.** Sieć `default` ma regułę SSH z `0.0.0.0/0`. W sieci `thesis-bench-net` SSH jest dozwolony tylko
  z mojego IP, a ruch testowy tylko z podsieci 10.10.0.0/24 (serwer 10.10.0.10, generator 10.10.0.20).

```
            mój IP (tylko SSH :22)
                   │
   ┌───────────────┴────────── europe-west1-<strefa>, VPC thesis-bench-net 10.10.0.0/24 ─────────────┐
   │  generator 10.10.0.20: n2-highcpu-32 (spot)        serwer 10.10.0.10: n2-highcpu-8 (spot)       │
   │  k6, kontroler remote_run.sh (tmux), seed, ──IP wewn.──▶ Docker: app (1 CPU*, 2 GB)             │
   │  vmstat -> *_gencpu.txt              ──ssh──────────▶   Postgres 16 (3 CPU, 2 GB)               │
   │        │                                                docker stats + vmstat -> *_hostcpu.txt  │
   │        └──▶ gs://<projekt>-thesis-bench-results (wyniki, status.txt)                           │
   └───────────────────────────────────────────────────────────────────────────────────────────────┘
```

\* Limit CPU aplikacji: `APP_CPUS` (docker compose `cpus` i `GOMAXPROCS`), na GCP 1 (`remote_run.sh`; zmiana:
`gcp_run.sh --set APP_CPUS=<n>`), lokalnie 2. Kalibracja A1 z 2 CPU nie nasyciła się do sufitu rampy (O1 12 000,
O3 4 000 RPS), więc wąskim gardłem nie była aplikacja. Limit i GOMAXPROCS są sprawdzane przed k6 w każdym przebiegu
i w bramce po `gcp_smoke`, zapisywane w `_meta.json` (`app_cpus`, `app_nano_cpus`, `app_gomaxprocs`). Gotowe wyniki
z innym `APP_CPUS` w katalogu bloku zatrzymują `run_blocks.sh` (kod 3), zamiast zostać pominięte jako gotowe.
Na generatorze (trwały dysk) `remote_run.sh` przenosi takie `results/gcp`, `results/gcp_smoke` i ich logi bloków
do `~/results_old/<data>_app_cpus_inne/` (poza `results/`), żeby `sync_results` nie przywrócił ich w kubełku.

Obie maszyny: Ubuntu 24.04, `min_cpu_platform = "Intel Ice Lake"`, ta sama strefa, dysk pd-balanced 30 GB,
`instance_termination_action = STOP`, `max_run_duration = 12 h`. Konto usługi ma uprawnienia tylko do tych dwóch maszyn
(stop/describe) i do kubełka.

## 2. Pliki

| plik | gdzie działa | rola |
|---|---|---|
| `main.tf`, `variables.tf`, `outputs.tf` | laptop | zasoby (sieć, zapora, SA, kubełek, 2 VM spot, budżet 20/50/80) |
| `terraform.tfvars.example` | laptop | wzór `terraform.tfvars` (projekt, konto rozliczeniowe, region/strefa) |
| `startup.sh` | obie VM | 1. start: Docker, Go 1.26.0, k6 v2.3.0, narzędzia, strażnik; potem `poweroff` |
| `pick_zone.sh` | laptop | **tylko odczyt**: strefy z N2 + Ice Lake, limity CPU |
| `gcp_up.sh` | laptop | `terraform plan/apply` z bieżącym IP, zapis `gcp.env` |
| `gcp_run.sh <bloki>` | laptop | start, SSH, synchronizacja, przygotowanie, kontroler w tmux na generatorze |
| `remote_run.sh` | generator | `run_blocks.sh --reset-db`, `make_rates.sh` po A1, kopia do GCS, wyłączenie obu VM |
| `gcp_status.sh` | laptop | stan maszyn (czy TERMINATED), ostatnie wpisy kontrolera, a przy działającym generatorze stan z ostatnio zmienianego logu bloku i ekran sesji tmux `bench` |
| `gcp_fetch.sh` | laptop | wyniki z kubełka do `results/`: domyślnie tylko `results/gcp` (bez `seria_*/ceiling*/`), `results/gcp_bmini` i `results/blocks_logs`; `--ceiling` dokłada rampy z innym sufitem, `--all` cały kubełek (archiwa `*_broken`, `*_app2cpu`, `gcp_smoke`) |
| `gcp_teardown.sh` | laptop | pobranie wyników, `terraform destroy`, sprzątanie i kontrola przez `gcloud` |

Zmiany w `loadtests/` (działają też lokalnie, bez zmian zachowania przy pustym `SERVER`):
`run_experiment.sh` (tryb dwóch maszyn `SERVER=<IP>`, `_gencpu.txt`, CPU generatora w `_meta.json`),
`run_blocks.sh` (bloki `gcp_*`, `--reset-db`, `--rates`, ponawianie zakłóconych przebiegów, bramka CPU generatora),
`reset_db.sh` (baza od zera + seed + kontrola liczności), `make_rates.sh` (SAT z A1),
`lib/runlib.sh` (wspólne z `run_matrix.sh`), `wait_ready.sh` (`WAIT_HOST`).

## 3. Plan testów (od piątku)

Każda sesja < 11 h (`--max-hours 11`; twardy limit maszyn to 12 h `max-run-duration`). Powody podziału:
A2 i B potrzebują punktów nasycenia z A1 **na GCP** (inne CPU niż laptop); A2 w jakości docelowej (180 przebiegów
× 6,75 min) to ~23 h, więc dzieli się po pełnych powtórzeniach (`A2_ONLY_REPS`): każda sesja zawiera komplet konfiguracji,
interfejsów i operacji w kolejności losowanej w obrębie powtórzenia. Mini B to osobna sesja.
Czasy: `run_blocks.sh --dry-run` z narzutem 45 s na przebieg (lokalnie mierzone 13–15 s, na dwóch maszynach dochodzi ssh
i seed przez sieć, więc szacunek jest z zapasem) + pauza 45 s + przygotowanie + rezerwa na ponowienia zakłóconych.

Stan 4 XII 2026: sesja 1 (smoke + A1 C0/C2, 1 CPU) i dogrywka REST O1 wykonane; `loadtests/rates_gcp.env` w repo.
Dalsze sesje (czasy z `run_blocks.sh --dry-run` + pauza 45 s na przebieg + przygotowanie ~20 min w pierwszej sesji
po wymianie maszyn, ~10 min w kolejnych; koszt obu maszyn w europe-west1: spot 1,46 zł/h, na żądanie 6,47 zł/h, p. 5):

| sesja | zawartość | przebiegi | czas | spot | na żądanie |
|---|---|---|---|---|---|
| 0 | wymiana maszyn na spot (`terraform.tfvars`: bez `provisioning_model`), `gcp_up.sh` | – | ~5 min | – | – |
| 1 | `gcp_smoke` (bramka CPU generatora przy 50% SAT + B przez gRPC) + `gcp_a1` tylko C5 (12 ramp) | 18 | ~3,9 h | 5,70 zł | 25,20 zł |
| | **przerwa:** przegląd smoke i ramp C5, tag `v1.0-a2` | | | | |
| 2 | `gcp_a2` powt. 1 (50% SAT, C0–C5 × 3 interfejsy × O1/O3) | 36 | ~4,7 h | 6,90 zł | 30,40 zł |
| 3 | `gcp_a2` powt. 2 | 36 | ~4,7 h | 6,90 zł | 30,40 zł |
| 4 | `gcp_b_mini`: napastnik O3 6000/s, legalni 30% SAT, C0/C4/C5 × 3 interfejsy, oś 60/120/90 s | 9 | ~1,1 h | 1,60 zł | 7,10 zł |
| | **razem do mini-B** | 99 | ~14,4 h | **≈ 21 zł** | **≈ 93 zł** |
| 5–7 | `gcp_a2` powt. 3, 4, 5 (po ~4,7 h) | 108 | ~14,1 h | 20,60 zł | 91,20 zł |
| 8 | `gcp_b` (oś 120/300/180 s, 3 powt., 6000/s); drugi poziom 3000/s to druga taka sesja | 27 | ~5,3 h | 7,70 zł | 34,30 zł |

A2 jest podzielone po jednym powtórzeniu (~4,7 h zamiast ~9,2 h): na spocie wywłaszczenie zatrzymuje obie maszyny
i czeka na ręczne wznowienie, więc krótsza sesja to krótsze okno, w którym przestój może trwać długo (np. w nocy).
Każda sesja ma komplet konfiguracji, interfejsów i operacji w kolejności losowanej w obrębie powtórzenia.
Sesje 3 i 4 można połączyć (`--set A2_ONLY_REPS=2 gcp_a2 gcp_b_mini`, ~5,7 h).

```bash
# 0. wymiana maszyn na spot (dyski generatora i serwera powstaną od nowa; wyniki są w kubełku i na laptopie)
terraform -chdir=infra/gcp plan -var "my_ip_cidr=$(curl -s https://ifconfig.me)/32"   # oczekiwane: 2 maszyny + 2 powiązania IAM (replace)
infra/gcp/gcp_up.sh
# 1. smoke + rampy C5 (bez tagu; gcp_a1 bierze sufity z run_blocks.sh: REST O1 18 000/27 min, O1 12 000/18 min, O3 6000/9 min)
infra/gcp/gcp_run.sh --set A1_CFGS=C5 gcp_smoke gcp_a1
infra/gcp/gcp_status.sh                                          # postęp; po końcu: 2 x TERMINATED
#    pobranie wyników (ręcznie albo gcp_fetch.sh) i przegląd:
~/venv-thesis/bin/python analysis/saturation.py gcp seria_a O1_ramp C5
~/venv-thesis/bin/python analysis/saturation.py gcp seria_a O3_ramp C5
~/venv-thesis/bin/python analysis/sat_bottleneck.py gcp O1 C5    # kto wyznaczył nasycenie C5 (serwer czy generator)
git tag -a v1.0-a2 -m "kod zamrożony dla A2 na GCP"            # gcp_run.sh odmówi gcp_a2 bez tego tagu na HEAD
# 2-3. A2, po jednym powtórzeniu na sesję
infra/gcp/gcp_run.sh --set A2_ONLY_REPS=1 gcp_a2
infra/gcp/gcp_run.sh --set A2_ONLY_REPS=2 gcp_a2
# 4. pilotaż serii B
infra/gcp/gcp_run.sh gcp_b_mini
```

**Po wywłaszczeniu spot** (`gcp_status.sh`: maszyny TERMINATED przed końcem, w `status.txt` brak „KONIEC”): **ta sama
komenda** co w przerwanej sesji. Gotowe przebiegi są pomijane, przerwany robiony od nowa (sprawdzone w
`loadtests/tests/test_run_blocks.sh` dla ramp C5, A2 z `A2_ONLY_REPS` i mini-B). Strata: bieżący przebieg (≤ 28 min przy
rampie REST O1, ≤ 7 min w A2) i ~10 min przygotowania. Przy `ZONE_RESOURCE_POOL_EXHAUSTED` (kod 5): p. 6, ryzyko 1.

**Skąd maszyny biorą kod:** wyłącznie z laptopa. `gcp_run.sh` pakuje pliki śledzone przez git + nowe nieignorowane
(bez `results/`) i wysyła je przez `gcloud compute ssh`; tokeny JWT i klucz TLS osobno (`gcloud compute scp`). Nic nie jest
klonowane z GitHuba (z GitHuba pobierana jest tylko binarka k6 w `startup.sh`), więc `git push` nie jest potrzebny.
Commit (i liczba niezatwierdzonych zmian) trafia do `.bench_commit`, a z niego do `_meta.json` każdego przebiegu.
Tag `v1.0-a2` jest lokalny; `gcp_run.sh` przy bloku `gcp_a2` wymaga, żeby HEAD był dokładnie tym tagiem i drzewo było
czyste (wyłączenie: `A2_TAG_CHECK=0`).

Decyzje przyjęte w kodzie (domyślne w `run_blocks.sh`; zmiana przez `gcp_run.sh --set ZMIENNA=WARTOŚĆ`, wielokrotnie):
- **A1 O1 do 12 000 RPS w 18 min.** Lokalnie REST O1 i gRPC O1 ograniczał wspólny host (aplikacja zajmowała 129% i 155%
  z 200%), więc na osobnym generatorze aplikacja może przenieść więcej niż 8000. **REST O1 do 18 000 w 27 min**
  (`A1_REST_O1_MAX`, `A1_REST_O1_RAMP`; dogrywka 3 XII: z 1 CPU nie nasycił się do 12 000, SAT 16 160).
- **Rampy C5 w kalibracji** (`A1_CFGS`, domyślnie `C0 C2`): utrata przepustowości przy pełnym zestawie zabezpieczeń.
  Same C5 dla wszystkich interfejsów i O1/O3, 2 powtórzenia, te same sufity: `--set A1_CFGS=C5 gcp_a1` (12 ramp).
- **A1 O3 do 6000 RPS w 9 min** (było 4000 / 6 min; tempo bez zmian, ~667 RPS/min). A1 z 2 CPU aplikacji (2 XII 2026)
  nie nasyciła REST i gRPC O3 do sufitu 4000, a REST O3 zużywał przy 3940 RPS ok. 1 rdzeń aplikacji (97% w `docker stats`),
  więc przy `APP_CPUS=1` nasyciłby się w okolicy sufitu. Koszt: +12 × 3 min ≈ +0,6 h. Zmiana: `--set A1_O3_MAX=… --set A1_O3_RAMP=…m`.
- **Dogrywka części A1** (`A1_IFACES`, `A1_OPS`): np. REST O1 z sufitem 18 000 w 27 min (A1 z 1 CPU, 3 XII 2026: REST O1
  bez nasycenia do 12 000). Gotowe rampy z innym sufitem (`params.MAXRATE` w `_meta.json`) `run_blocks.sh` przenosi przed
  blokiem do `seria_a/ceiling<N>k/` (np. `ceiling12k/`): nie są pomijane jako gotowe, a `saturation.py` ich nie czyta
  (tylko katalog serii). Działa też na generatorze (trwały dysk). Dogrywka z 3 XII:
  `infra/gcp/gcp_run.sh --set A1_IFACES=rest --set A1_OPS=O1 gcp_a1` (~2,2 h; sufit 18 000 / 27 min jest już domyślny).
- **Bramka CPU generatora w `gcp_smoke` przy realnym tempie pomiarów**, nie przy suficie rampy (3 XII REST O1 C2 przy
  12 000 RPS dał p90 72%, ale przy przeciążonym serwerze, gdy k6 dokłada VU): REST O1 C2 i gRPC O3 C2 przy
  `GEN_FRAC` (domyślnie `A2_FRAC`) × SAT oraz przebieg serii B w C5 przez gRPC (`GEN_B_IFACE`; legalni 30% SAT gRPC O3 + napastnik
  `ATTACK_RATE_B` przez 50 s, prawie same 429 przez TLS). Koszt generatora to głównie TLS × zrealizowane RPS
  (A1 C2, faza zdrowa: REST ~4%, GraphQL ~4%, gRPC 5–6,5% maszyny na 1000 RPS; bez TLS nawet przeciążenie ≤ 13%),
  więc gRPC w C4/C5 to najcięższy dla generatora przypadek serii B. Bez SAT w pliku tempa (przed A1) sufity ramp.
  Wymuszenie tempa: `GEN_TEST_RATE`, `GEN_TEST_RATE_O3`.
- **A2: C0 C1 C2 C3 C4 C5, 5 powtórzeń, DURATION 300 s** (`A2_CFGS`, `A2_REPS`, `A2_DURATION`, `A2_ONLY_REPS`).
- **A2 przy 50% SAT, nie 70% jak w pilotażu** (`A2_FRAC`, domyślnie 0.5; zapis w `_meta.json` jako `params.LOAD_FRAC`).
  A2 mierzy narzut zabezpieczeń, a nie zachowanie przy przeciążeniu. W prostym modelu kolejki (M/M/1) czas odpowiedzi
  R = S / (1 − ρ), więc względny wzrost czasu obsługi o δ/S (narzut C1–C5) daje wzrost R ok. (δ/S) / (1 − ρ):
  przy ρ = 0,7 narzut jest wzmacniany ok. 3,3×, przy ρ = 0,5 ok. 2×, a ogon (p95) rośnie jeszcze szybciej. Przy 70%
  konfiguracja z dużym narzutem (C5: TLS + JWT + walidacja + limity) może zbliżyć się do ρ ≈ 1 względem SAT wyznaczonego
  w C0 i A2 mierzyłoby wtedy jej nasycenie zamiast narzutu. Dochodzi niepewność samego SAT (rozrzut powtórzeń A1 5–12%,
  inna maszyna fizyczna w każdej sesji). 50% zostawia zapas na oba efekty. Gotowe przebiegi A2 z inną frakcją
  `run_blocks.sh` zatrzymuje kodem 3 (nie pomija ich jako gotowych); brak `LOAD_FRAC` w `_meta.json` oznacza 0.7.
- **Seria B, „ten sam napastnik”** (`gcp_b`, pilotaż `gcp_b_mini`): napastnik z jednym tokenem wysyła ciężkie
  zapytanie O3 (`B_OP`) ze **stałym tempem dla wszystkich interfejsów**, `ATTACK_RATE_B` = 6000/s (drugi poziom:
  `--set B_ATTACK_RATES="6000 3000"`), zamiast mnożnika SAT danego interfejsu (5×/10× SAT dawało różną siłę ataku dla
  REST, GraphQL i gRPC i przekraczało możliwości generatora). Legalni = 30% SAT danego interfejsu dla `B_LEGIT_OP`
  (domyślnie O3, jak napastnik; `LEGIT_OP` w `seria_b.js`), wiele tokenów. Konfiguracje C0/C4/C5 (`B_CFGS`).
  `gcp_b`: oś 120/300/180 s, 3 powtórzenia (`B_REPS`), `results/gcp/seria_b`. `gcp_b_mini`: 60/120/90 s, 1 powtórzenie,
  osobny katalog `results/gcp_bmini/seria_b` (pilotaż nie liczy się jako gotowy przebieg pełnej serii).
- Skutki zmiennych (czasy faz, rampa, sufit, siła ataku) zapisuje `_meta.json` każdego przebiegu.

Wznowienie po przerwaniu spot, po błędzie albo po limicie czasu: **to samo polecenie `gcp_run.sh`**. Gotowe przebiegi
(`_meta.json` z `k6_exit 0`) są pomijane, przerwany przebieg jest robiony od nowa, a przed blokiem baza jest znowu resetowana.

## 4. Kroki uruchomienia

1. **Narzędzia** (laptop/WSL): Google Cloud CLI (`gcloud`), Terraform ≥ 1.6, `jq`.
   `gcloud auth login` i `gcloud auth application-default login` (Terraform korzysta z ADC).
2. **Projekt i rozliczenia:** osobny projekt (`gcloud projects create ...` lub konsola), podpięte konto rozliczeniowe.
   Włącz Compute Engine API (`gcloud services enable compute.googleapis.com --project <projekt>`), resztę API włączy Terraform.
3. **Limity CPU (wniosek, 1–2 dni robocze zapasu, zwykle szybciej):** potrzeba 40 vCPU N2 (32 + 8) w regionie.
   Sprawdź: `PROJECT=<projekt> infra/gcp/pick_zone.sh europe-west1` (wypisze `CPUS`, `N2_CPUS`, `PREEMPTIBLE_CPUS`, `CPUS_ALL_REGIONS`).
   Konsola: *IAM i administracja → Limity i dostępność systemu* → filtr `compute.googleapis.com`, region `europe-west1`:
   - `CPUs` (CPUS-per-project-region): **48**
   - `N2 CPUs` (N2-CPUS-per-project-region): **48**
   - `CPUs (all regions)` (CPUS-ALL-REGIONS-per-project): **48**. Nowe projekty mają tu często 32, a to blokuje 40 vCPU.
   - jeśli `Preemptible CPUs` > 0, maszyny spot liczą się do niego, a nie do CPUS: wtedy też ≥ 48.
   To samo dla `europe-west4`, jeśli ma być zapasowy. 48 zamiast 40 daje zapas na ewentualną zmianę typu maszyny.
   Z CLI (wymaga `gcloud beta`): `gcloud beta quotas preferences create --service=compute.googleapis.com
   --quota-id=N2-CPUS-per-project-region --preferred-value=48 --dimensions=region=europe-west1 --project=<projekt>
   --preference-id=n2-ew1 --justification="load testing for MSc thesis, 2 VMs, short runs"` (analogicznie pozostałe ID).
   Konto w okresie próbnym (free trial) nie dostanie maszyn spot ani większych limitów: trzeba przejść na konto płatne.
4. **Strefa:** `infra/gcp/pick_zone.sh europe-west1` i wpisanie strefy z N2 i Ice Lake do `terraform.tfvars`.
5. `cd infra/gcp && cp terraform.tfvars.example terraform.tfvars` i uzupełnienie: `project_id`, `billing_account`
   (`gcloud billing accounts list`), `zone`, `budget_currency` (waluta konta rozliczeniowego, zwykle PLN).
6. `./gcp_up.sh`: plan, potwierdzenie „tak”, apply (~2 min). Maszyny instalują się ok. 5 min i same się wyłączają.
   `./gcp_status.sh` powinien pokazać 2 × TERMINATED.
7. Piątek: polecenia z p. 3.

### Jak sprawdzić, że maszyny są wyłączone

```bash
infra/gcp/gcp_status.sh        # "OK: wszystkie maszyny wyłączone (TERMINATED)"
gcloud compute instances list --project <projekt> --filter="labels.project=thesis-bench" \
  --format="table(name,status,lastStopTimestamp)"
```
`TERMINATED` oznacza wyłączoną maszynę: CPU, RAM i zewnętrzny IP nie są naliczane, płacisz tylko za dyski.
`RUNNING`, `STOPPING`, `PROVISIONING`, `STAGING` oznaczają naliczanie. Awaryjnie:
`gcloud compute instances stop thesis-bench-generator thesis-bench-server --zone <strefa> --project <projekt>`.
Po `gcp_teardown.sh` lista powinna być pusta. Dodatkowo w konsoli: *Rozliczenia → Raporty*, filtr na projekt
(dane pojawiają się z opóźnieniem do ~24 h).

## 5. Koszt

Ceny z oficjalnych stron Google pobrane 1.12.2026 (strony cennika renderują tabele per region; wartości dla
europe-west1/4 odczytane z danych strony):
`cloud.google.com/spot-vms/pricing`, `cloud.google.com/products/compute/pricing/general-purpose`,
`cloud.google.com/compute/disks-image-pricing`, `cloud.google.com/vpc/network-pricing`, `cloud.google.com/storage/pricing`.
Kurs NBP (tabela A 233/A/NBP/2026, 2026-12-01): **1 USD = 4,0779 zł**.

| pozycja, USD/h | europe-west1 spot | europe-west1 na żądanie | europe-west4 spot | europe-west4 na żądanie |
|---|---|---|---|---|
| n2-highcpu-32 (generator) | 0,283296 | 1,261888 | 0,444896 | 1,262912 |
| n2-highcpu-8 (serwer) | 0,070824 | 0,315472 | 0,111224 | 0,315728 |
| 2 × zewnętrzny IPv4 (tylko gdy VM działa) | 0,005 | 0,010 | 0,005 | 0,010 |
| **razem za godzinę pracy obu** | **0,3591 $ = 1,46 zł** | 1,5874 $ = 6,47 zł | 0,5611 $ = 2,29 zł | 1,5886 $ = 6,48 zł |

Pozostałe: pd-balanced 0,10 $/GiB-mies. (ew1; ew4 0,11), czyli 60 GB ≈ 0,80 zł/dobę także przy wyłączonych maszynach;
GCS Standard 0,000027397 $/GiB-h (~0,02 $/GiB-mies.); transfer do internetu (pobranie wyników) Premium 0,12 $/GiB
po pierwszym bezpłatnym 1 GiB/mies. (tabela domyślnego regionu na stronie cennika).
Ceny spot GCP mogą się zmieniać (najwyżej raz na 30 dni): przed piątkiem warto zerknąć jeszcze raz.

Szacunek pierwotnego planu z 1 XII (31,2 h pracy obu maszyn; dyski 12 dni od `apply` do `teardown`; ~9 GB wyników;
A2 przy 70% SAT, 2 CPU aplikacji). Aktualne sesje i ich koszt: tabela w p. 3.

| sesja | godziny | europe-west1 spot | europe-west1 na żądanie | europe-west4 spot |
|---|---|---|---|---|
| 1: smoke + A1 | 5,9 | 8,68 zł | 38,39 zł | 13,57 zł |
| 2: A2 powt. 1–2 | 9,3 | 13,62 zł | 60,20 zł | 21,28 zł |
| 3: A2 powt. 3–4 | 9,3 | 13,62 zł | 60,20 zł | 21,28 zł |
| 4: A2 powt. 5 | 4,7 | 6,93 zł | 30,62 zł | 10,82 zł |
| 5: mini B | 1,9 | 2,84 zł | 12,57 zł | 4,44 zł |
| dyski 12 dni + GCS + pobranie ~9 GB | – | 13,87 zł | 13,87 zł | 14,83 zł |
| **razem** | **31,2** | **≈ 60 zł** | **≈ 216 zł** | **≈ 86 zł** |

Przerwanie spot kosztuje dodatkowo bieżący przebieg (≤ 28 min przy rampie REST O1, ≤ 7 min w A2) i ok. 10 min ponownego przygotowania. Budżet z alarmami
20/50/80 zł obejmuje cały projekt: przy spot w europe-west1 alarm 20 zł zadziała w sesji 2, a 50 zł w sesji 4 lub 5 (to
oczekiwane). 80 zł oznacza, że coś działało za długo albo kampania idzie na żądanie (wtedy podnieś `budget_alerts`).
**Budżet tylko ostrzega, nie zatrzymuje maszyn.**

## 6. Ryzyka

1. **Brak maszyn spot** (`ZONE_RESOURCE_POOL_EXHAUSTED` przy starcie; `gcp_run.sh` to rozpoznaje, wyłącza maszyny i kończy z kodem 5).
   Kolejność reakcji: (a) ponowić za 15–30 min; (b) inna strefa z `pick_zone.sh` (`zone` w `terraform.tfvars` +
   `gcp_up.sh`; maszyny i dyski powstaną od nowa, a wyniki są w kubełku, więc pobierz je wcześniej `gcp_fetch.sh`);
   (c) region europe-west4 (`region`, `zone`, ok. +45% za spot, nowe limity CPU w tym regionie); (d) awaryjnie
   `provisioning_model = "STANDARD"` (ok. 4,4× drożej, ≈ 105 zł za cały plan). Plan (d) nie ma przerwań, więc nadaje się
   też, gdy spot przerywa co godzinę.
2. **Częste przerwania spot w trakcie.** Każde kończy się wyłączeniem obu maszyn (skrypt zamknięcia generatora +
   strażnik serwera) i wymaga ręcznego `gcp_run.sh` (laptop śpi, więc nikt nie wznowi). Najgorszy przypadek: piątkowa sesja 2
   staje w nocy na kilka godzin. Gotowe przebiegi zostają.
3. **Limity CPU.** Bez podniesienia `CPUS_ALL_REGIONS` (często 32) i `N2_CPUS` start się nie uda. Wniosek złóż od razu
   po założeniu projektu. Konta próbne nie dostaną spot ani wyższych limitów.
4. **A1 może się nie nasycić do sufitu** (O1 12 000, O3 6000). `make_rates.sh` wtedy nie zapisze `rates_gcp.env`, a A1 dla
   tej operacji trzeba powtórzyć z wyższym sufitem (np. `--set A1_O1_MAX=16000 --set A1_O1_RAMP=24m`) w nowym katalogu
   wyników albo po przeniesieniu starych przebiegów. Ramp A1 nie ma w bramce
   CPU generatora, ale CPU generatora jest w `_meta.json` każdego przebiegu, a kontroler na końcu wypisuje przebiegi z p90 ≥ 60%.
   Awaryjnie, ręcznie i po przejrzeniu wyników: `loadtests/make_rates.sh --ceil-as-sat gcp results/gcp/rates_gcp.env`
   przyjmuje sufit rampy jako SAT dla kombinacji bez nasycenia (linia z komentarzem „SUFIT rampy (--ceil-as-sat)”,
   lista w nagłówku pliku). To dolne ograniczenie przepustowości, nie punkt nasycenia, więc A2 przy `A2_FRAC` takiego SAT
   obciąża serwer słabiej; trzeba to opisać w pracy. `remote_run.sh` flagi nie używa.
5. **Generator w serii B.** Napastnik 6000/s z jednym tokenem w C4/C5 dostaje prawie same 429 (tanie po stronie
   serwera, ale TLS i parsowanie odpowiedzi kosztują generator), w C0 ciężkie O3 przy 6000/s przeciąża serwer i rośnie
   liczba VU. Jeśli generator nie nadąży, widać to w `gen_cpu_busy_p90`, `dropped_iterations` i w stosunku
   zrealizowanych żądań napastnika; w pracy raportowane jest faktycznie osiągnięte tempo ataku.
6. **Zmienność między maszynami.** Po zatrzymaniu i starcie maszyna może trafić na inny host fizyczny (ten sam typ CPU
   dzięki `min_cpu_platform`). A2 jest podzielone po pełnych powtórzeniach (każde z kompletem konfiguracji w kolejności
   losowanej), więc różnica między sesjami trafia do zmienności między powtórzeniami, a nie do różnic między konfiguracjami.
   Sesję przebiegu wyznacza `start` w `_meta.json` (i `results/gcp/controller_status.txt`).
7. **Waluta budżetu.** `budget_currency` musi być walutą konta rozliczeniowego, inaczej `apply` zgłosi błąd budżetu.
8. **Nie testowane w chmurze.** Tryb dwóch maszyn sprawdziłem lokalnie przez atrapę `ssh` (ten sam host): przebiegi
   REST C0 i gRPC C2 (TLS + JWT), reset bazy, bramka CPU i ponawianie zakłóconego przebiegu. `terraform validate`
   i `terraform fmt` przechodzą (Terraform 1.9.8, providery google/google-beta 6.x). `terraform plan` i skrypty
   `gcp_*.sh` wymagają już konta GCP i `gcloud`. Pierwsze uruchomienie (sesja 1) zaczyna się od testu
   dymnego, więc ewentualny błąd wyjdzie w ciągu ~20 min.
