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
   │  k6, kontroler remote_run.sh (tmux), seed, ──IP wewn.──▶ Docker: app (2 CPU, 2 GB)              │
   │  vmstat -> *_gencpu.txt              ──ssh──────────▶   Postgres 16 (3 CPU, 2 GB)               │
   │        │                                                docker stats + vmstat -> *_hostcpu.txt  │
   │        └──▶ gs://<projekt>-thesis-bench-results (wyniki, status.txt)                           │
   └───────────────────────────────────────────────────────────────────────────────────────────────┘
```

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
| `gcp_status.sh` | laptop | stan maszyn (czy TERMINATED) i ostatnie wpisy kontrolera |
| `gcp_fetch.sh` | laptop | wyniki z kubełka do `results/` |
| `gcp_teardown.sh` | laptop | pobranie wyników, `terraform destroy`, sprzątanie i kontrola przez `gcloud` |

Zmiany w `loadtests/` (działają też lokalnie, bez zmian zachowania przy pustym `SERVER`):
`run_experiment.sh` (tryb dwóch maszyn `SERVER=<IP>`, `_gencpu.txt`, CPU generatora w `_meta.json`),
`run_blocks.sh` (bloki `gcp_*`, `--reset-db`, `--rates`, ponawianie zakłóconych przebiegów, bramka CPU generatora),
`reset_db.sh` (baza od zera + seed + kontrola liczności), `make_rates.sh` (SAT z A1),
`lib/runlib.sh` (wspólne z `run_matrix.sh`), `wait_ready.sh` (`WAIT_HOST`).

## 3. Plan testów na piątek

Dwie sesje, bo (1) A2 i mini B potrzebują punktów nasycenia z A1 **na GCP** (inne CPU niż laptop), a (2) jedna sesja
musi się zmieścić w 12 h (`max-run-duration`). Czasy z szacunków `run_blocks.sh --dry-run` z narzutem 45 s na przebieg
(lokalnie mierzone 13–15 s, na dwóch maszynach dochodzi ssh i seed przez sieć, więc szacunek jest z zapasem) i pauzą 45 s.

| sesja | blok | przebiegi | czas |
|---|---|---|---|
| 1 | przygotowanie (start, sync, budowa obrazów, venv) | – | ~20 min |
| 1 | `gcp_smoke`: 3 interfejsy w C5 (200 RPS, 30 s) + REST O1 C0/C2 przy 8000 RPS (60 s); **bramka: p90 CPU generatora < 60%, inaczej stop** | 5 | ~12 min |
| 1 | `gcp_a1`: rampy (O1 do 8000/12 min, O3 do 4000/6 min) × C0, C2 × 3 interfejsy × 2 powt. | 24 | ~4,2 h |
| 1 | `make_rates.sh` → `results/gcp/rates_gcp.env` | – | 1 min |
| | **przerwa:** `gcp_fetch.sh`, przegląd SAT, `cp results/gcp/rates_gcp.env loadtests/rates_gcp.env`, commit | | |
| 2 | `gcp_a2`: 70% SAT, C0 C2 C3 C4 C5 × 3 interfejsy × O1/O3 × 3 powt., 30 s + 180 s + 30 s, kolejność losowana w powt. | 90 | ~8,3 h |
| 2 | ponowienia zakłóconych (C0: RPS < 95% zadanego / skok p95), do 2 na przebieg | ~2–4 | ~0,2 h |
| 2 | `gcp_b_mini`: O3 × 5 SAT, legalni 30% SAT, C0/C4/C5 × 3 interfejsy × 2 powt., oś 60/120/90 s | 18 | ~1,8 h |
| | **razem** | 137 | **~4,7 h + ~10,4 h ≈ 15 h** |

```bash
infra/gcp/gcp_run.sh gcp_smoke gcp_a1          # sesja 1 (~4,7 h); laptop może spać
infra/gcp/gcp_fetch.sh                          # po zakończeniu: wyniki + rates_gcp.env do przejrzenia
cp results/gcp/rates_gcp.env loadtests/rates_gcp.env && git add loadtests/rates_gcp.env && git commit -m "rates_gcp.env"
infra/gcp/gcp_run.sh gcp_a2 gcp_b_mini          # sesja 2 (~10,4 h; --max-hours 11 pilnuje limitu 12 h)
```

Decyzje przyjęte w kodzie (zmiana zmiennymi, bez edycji):
- **A2 bez C1** (`A2_CFGS="C0 C2 C3 C4 C5"`), jak w `run_matrix.sh` (TLS i JWT razem w C2). Z C1: `A2_CFGS="C0 C1 C2 C3 C4 C5"`,
  108 przebiegów, ok. +1,6 h, więc sesja 2 nie zmieści się w 11 h i mini B trzeba dokończyć osobno.
- **Wariant mini B: O3 × 5** (`B_OP`, `B_MULT`). To najsłabszy z trzech wariantów macierzy, a więc jedyny o realnej
  szansie, że generator go zrealizuje. Oś czasu skrócona do 60/120/90 s (`B_LEGIT_ONLY`, `B_ATTACK_DUR`, `B_RECOVER`; pełna to 120/300/180).
- **Sufity ramp A1 jak lokalnie** (`A1_O1_MAX=8000`, `A1_O1_RAMP=12m`, `A1_O3_MAX=4000`, `A1_O3_RAMP=6m`), czyli to samo
  nachylenie. Jeśli któryś interfejs nie nasyci się do sufitu, `make_rates.sh` nie zapisze pliku (zob. Ryzyka).
- Każdą z tych zmiennych zmienisz bez edycji kodu: `gcp_run.sh --set A2_CFGS="C0 C1 C2 C3 C4 C5" ...`
  (opcja wielokrotna). Ich skutki (czasy faz, rampa, sufit, siła ataku) zapisuje `_meta.json` każdego przebiegu.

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

Szacunek dla planu z p. 3 (15,1 h pracy obu maszyn; dyski 7 dni od `apply` do `teardown`; ~4–5 GB wyników):

| | europe-west1 spot | europe-west1 na żądanie | europe-west4 spot | europe-west4 na żądanie |
|---|---|---|---|---|
| sesja 1 (4,7 h) | 6,88 zł | 30,42 zł | 10,75 zł | 30,45 zł |
| sesja 2 (10,4 h) | 15,23 zł | 67,32 zł | 23,80 zł | 67,37 zł |
| dyski 7 dni + GCS + transfer | 7,8 zł | 7,8 zł | 8,4 zł | 8,4 zł |
| **razem** | **≈ 30 zł** | **≈ 105 zł** | **≈ 43 zł** | **≈ 106 zł** |

Przerwanie spot kosztuje dodatkowo bieżący przebieg (≤ 12 min) i ok. 5 min ponownego przygotowania. Budżet z alarmami
20/50/80 zł obejmuje cały projekt: alarm 20 zł zadziała w trakcie sesji 2 przy spot (to oczekiwane), a 50 zł sygnalizuje,
że coś zostało włączone za długo. **Budżet tylko ostrzega, nie zatrzymuje maszyn.**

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
4. **A1 może się nie nasycić do 8000 RPS.** Lokalnie REST O1 i gRPC O1 ograniczał wspólny host. Na osobnym generatorze
   aplikacja (2 CPU) może przenieść więcej. `make_rates.sh` wtedy nie zapisze `rates_gcp.env`, a trzeba powtórzyć A1 dla
   tej operacji z wyższym sufitem (np. `A1_O1_MAX=12000 A1_O1_RAMP=18m`, +6 min na przebieg O1). Ramp A1 nie ma w bramce
   CPU generatora, ale CPU generatora jest w `_meta.json` każdego przebiegu, a kontroler na końcu wypisuje przebiegi z p90 ≥ 60%.
5. **Bramka CPU generatora mierzy 8000 RPS w REST O1** (`GEN_TEST_RATE`). B mini przy O3 × 5 SAT może wymagać więcej
   (np. 5 × ~2000 = 10 000 RPS O3, trzy zapytania). Jeśli generator nie nadąży, będzie to widać w `gen_cpu_busy_p90` i w
   stosunku zrealizowanych żądań napastnika.
6. **Zmienność między maszynami.** Po zatrzymaniu i starcie maszyna może trafić na inny host fizyczny (ten sam typ CPU
   dzięki `min_cpu_platform`). Dlatego sesja 2 (A2) wykonuje się w całości po jednym starcie, z kolejnością losowaną w
   obrębie powtórzenia, a SAT pochodzą z tego samego środowiska.
7. **Waluta budżetu.** `budget_currency` musi być walutą konta rozliczeniowego, inaczej `apply` zgłosi błąd budżetu.
8. **Nie testowane w chmurze.** Tryb dwóch maszyn sprawdziłem lokalnie przez atrapę `ssh` (ten sam host): przebiegi
   REST C0 i gRPC C2 (TLS + JWT), reset bazy, bramka CPU i ponawianie zakłóconego przebiegu. `terraform validate`
   i `terraform fmt` przechodzą (Terraform 1.9.8, providery google/google-beta 6.x). `terraform plan` i skrypty
   `gcp_*.sh` wymagają już konta GCP i `gcloud`. Pierwsze uruchomienie (sesja 1) zaczyna się od testu
   dymnego, więc ewentualny błąd wyjdzie w ciągu ~20 min.
