# Środowisko pomiarowe GCP: generator k6 + serwer (aplikacja i PostgreSQL w Dockerze, te same limity co lokalnie).
# Obie maszyny SPOT (przerwanie = STOP), max-run-duration 12 h z akcją STOP, osobna sieć VPC (sieć "default" ma regułę
# SSH z 0.0.0.0/0), SSH tylko z mojego IP, ruch testowy tylko po sieci wewnętrznej. NIE URUCHAMIAĆ bez akceptacji
# kosztów (README.md). Sprzątanie: ./gcp_teardown.sh

terraform {
  required_version = ">= 1.6"
  required_providers {
    google      = { source = "hashicorp/google", version = "~> 6.20" }
    google-beta = { source = "hashicorp/google-beta", version = "~> 6.20" }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
  # budżety (billingbudgets API) z poświadczeniami użytkownika wymagają projektu rozliczającego wywołania
  user_project_override = true
  billing_project       = var.project_id
}

# maszyny przez google-beta: scheduling.max_run_duration (limit czasu pracy) jest pewnie obsługiwane w tym providerze
provider "google-beta" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

data "google_project" "this" {}

locals {
  labels    = { project = var.name }
  subnet    = "10.10.0.0/24"
  server_ip = "10.10.0.10"
  gen_ip    = "10.10.0.20"
  spot      = var.provisioning_model == "SPOT"
}

resource "google_project_service" "svc" {
  for_each           = toset(["compute.googleapis.com", "storage.googleapis.com", "billingbudgets.googleapis.com"])
  service            = each.value
  disable_on_destroy = false
}

# ---------------- sieć ----------------
resource "google_compute_network" "bench" {
  name                    = "${var.name}-net"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.svc]
}

resource "google_compute_subnetwork" "bench" {
  name          = "${var.name}-subnet"
  network       = google_compute_network.bench.id
  region        = var.region
  ip_cidr_range = local.subnet
}

resource "google_compute_firewall" "ssh_me" {
  name          = "${var.name}-ssh-me"
  network       = google_compute_network.bench.name
  direction     = "INGRESS"
  source_ranges = [var.my_ip_cidr]
  target_tags   = [var.name]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# ruch testowy (8443-8445, 5432, 9101-9103) i SSH generator -> serwer: tylko z podsieci wewnętrznej
resource "google_compute_firewall" "internal" {
  name          = "${var.name}-internal"
  network       = google_compute_network.bench.name
  direction     = "INGRESS"
  source_ranges = [local.subnet]
  target_tags   = [var.name]
  allow { protocol = "tcp" }
  allow { protocol = "udp" }
  allow { protocol = "icmp" }
}
# Ruch wychodzący: domyślna reguła VPC (apt, Docker Hub, GitHub). Wejście z internetu poza SSH blokuje domyślne "deny".

# ---------------- konto usługi maszyn ----------------
# Uprawnienia tylko do tych dwóch maszyn (stop/describe: kontroler na generatorze wyłącza serwer i siebie,
# strażnik na serwerze sprawdza stan generatora) i do kubełka z wynikami.
resource "google_service_account" "bench" {
  account_id   = "${var.name}-vm"
  display_name = "thesis bench VMs"
  depends_on   = [google_project_service.svc]
}

resource "google_compute_instance_iam_member" "admin" {
  for_each      = { server = google_compute_instance.server.name, generator = google_compute_instance.generator.name }
  instance_name = each.value
  zone          = var.zone
  role          = "roles/compute.instanceAdmin.v1"
  member        = "serviceAccount:${google_service_account.bench.email}"
  # Powiązanie IAM na poziomie maszyny ginie razem z maszyną, a instance_name (stała nazwa) się nie zmienia, więc bez
  # tego wymiana maszyn (np. SPOT <-> STANDARD: preemptible wymusza nową maszynę) zostawiłaby nowe maszyny bez uprawnień
  # do zatrzymania siebie i drugiej maszyny (skrypt zamknięcia generatora, strażnik serwera), a plan by tego nie pokazał.
  lifecycle {
    replace_triggered_by = [google_compute_instance.server.id, google_compute_instance.generator.id]
  }
}

# ---------------- kubełek na wyniki (kopia z generatora; laptop może być uśpiony) ----------------
resource "google_storage_bucket" "results" {
  name                        = "${var.project_id}-${var.name}-results"
  location                    = var.region
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  force_destroy               = true # gcp_teardown.sh najpierw pobiera wyniki i pyta o potwierdzenie
  labels                      = local.labels
  depends_on                  = [google_project_service.svc]
}

resource "google_storage_bucket_iam_member" "results" {
  bucket = google_storage_bucket.results.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.bench.email}"
}

# ---------------- maszyny ----------------
locals {
  vms = {
    server = {
      type = var.server_type, ip = local.server_ip,
      # strażnik: wyłącza serwer, gdy generator nie działa (np. przerwanie spot generatora)
      shutdown = ""
    }
    generator = {
      type = var.generator_type, ip = local.gen_ip,
      # przy każdym zatrzymaniu generatora (koniec, błąd, przerwanie spot) zatrzymaj też serwer
      shutdown = "#!/bin/bash\ngcloud compute instances stop ${var.name}-server --zone ${var.zone} --async --quiet || true\n"
    }
  }
}

resource "google_compute_instance" "server" {
  provider                  = google-beta
  name                      = "${var.name}-server"
  machine_type              = local.vms.server.type
  zone                      = var.zone
  min_cpu_platform          = var.min_cpu_platform
  tags                      = [var.name]
  labels                    = merge(local.labels, { role = "server" })
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image  = var.image
      size   = var.disk_gb
      type   = var.disk_type
      labels = local.labels
    }
  }
  network_interface {
    subnetwork = google_compute_subnetwork.bench.id
    network_ip = local.vms.server.ip
    access_config {} # zewnętrzny IP (efemeryczny): SSH z mojego IP, apt/Docker Hub
  }
  scheduling {
    provisioning_model          = var.provisioning_model
    preemptible                 = local.spot
    automatic_restart           = false
    on_host_maintenance         = local.spot ? "TERMINATE" : "MIGRATE"
    instance_termination_action = "STOP"
    max_run_duration {
      seconds = var.max_run_hours * 3600
    }
  }
  service_account {
    email  = google_service_account.bench.email
    scopes = ["cloud-platform"]
  }
  metadata = {
    startup-script = templatefile("${path.module}/startup.sh", {
      role = "server", zone = var.zone, peer = "${var.name}-generator", bucket = google_storage_bucket.results.name
    })
  }
}

resource "google_compute_instance" "generator" {
  provider                  = google-beta
  name                      = "${var.name}-generator"
  machine_type              = local.vms.generator.type
  zone                      = var.zone
  min_cpu_platform          = var.min_cpu_platform
  tags                      = [var.name]
  labels                    = merge(local.labels, { role = "generator" })
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image  = var.image
      size   = var.disk_gb
      type   = var.disk_type
      labels = local.labels
    }
  }
  network_interface {
    subnetwork = google_compute_subnetwork.bench.id
    network_ip = local.vms.generator.ip
    access_config {}
  }
  scheduling {
    provisioning_model          = var.provisioning_model
    preemptible                 = local.spot
    automatic_restart           = false
    on_host_maintenance         = local.spot ? "TERMINATE" : "MIGRATE"
    instance_termination_action = "STOP"
    max_run_duration {
      seconds = var.max_run_hours * 3600
    }
  }
  service_account {
    email  = google_service_account.bench.email
    scopes = ["cloud-platform"]
  }
  metadata = {
    startup-script = templatefile("${path.module}/startup.sh", {
      role = "generator", zone = var.zone, peer = "${var.name}-server", bucket = google_storage_bucket.results.name
    })
    shutdown-script = local.vms.generator.shutdown
  }
}

# ---------------- budżet: alarmy e-mail przy 20 / 50 / 80 (waluta konta rozliczeniowego) ----------------
# Kwota budżetu = najwyższy próg; progi jako ułamki. Powiadomienia idą do administratorów i użytkowników konta
# rozliczeniowego (domyślni odbiorcy). Budżet NIE zatrzymuje wydatków, tylko ostrzega.
resource "google_billing_budget" "bench" {
  billing_account = var.billing_account
  display_name    = "${var.name}-budget"
  budget_filter {
    projects               = ["projects/${data.google_project.this.number}"]
    credit_types_treatment = "EXCLUDE_ALL_CREDITS"
  }
  amount {
    specified_amount {
      currency_code = var.budget_currency
      units         = tostring(max(var.budget_alerts...))
    }
  }
  dynamic "threshold_rules" {
    for_each = var.budget_alerts
    content {
      threshold_percent = threshold_rules.value / max(var.budget_alerts...)
      spend_basis       = "CURRENT_SPEND"
    }
  }
  depends_on = [google_project_service.svc]
}
