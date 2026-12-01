variable "project_id" {
  description = "identyfikator projektu GCP (najlepiej osobny projekt na pomiary)"
  type        = string
}

variable "billing_account" {
  description = "ID konta rozliczeniowego (XXXXXX-XXXXXX-XXXXXX) dla budżetu: gcloud billing accounts list"
  type        = string
}

variable "name" {
  description = "prefiks nazw zasobów i etykieta project=<name>"
  type        = string
  default     = "thesis-bench"
}

variable "region" {
  description = "europe-west1 (Belgia, najtańszy spot N2); zapasowo europe-west4"
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "strefa w regionie z N2 i Ice Lake (pick_zone.sh); przy braku maszyn spot zmień strefę albo region"
  type        = string
  default     = "europe-west1-b"
}

variable "my_ip_cidr" {
  description = "Twój publiczny IP z maską /32 (gcp_up.sh ustawia automatycznie)"
  type        = string
}

variable "generator_type" {
  type    = string
  default = "n2-highcpu-32"
}

variable "server_type" {
  description = "aplikacja (limit 2 CPU) + PostgreSQL (limit 3 CPU) w Dockerze, zapas na docker stats i system"
  type        = string
  default     = "n2-highcpu-8"
}

variable "min_cpu_platform" {
  type    = string
  default = "Intel Ice Lake"
}

variable "provisioning_model" {
  description = "SPOT (domyślnie) albo STANDARD (na żądanie, ok. 4,5x drożej w europe-west1)"
  type        = string
  default     = "SPOT"
  validation {
    condition     = contains(["SPOT", "STANDARD"], var.provisioning_model)
    error_message = "SPOT albo STANDARD"
  }
}

variable "max_run_hours" {
  description = "zabezpieczenie: maszyna zatrzymuje się (STOP) po tylu godzinach od każdego startu"
  type        = number
  default     = 12
}

variable "image" {
  type    = string
  default = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
}

variable "disk_gb" {
  type    = number
  default = 30
}

variable "disk_type" {
  type    = string
  default = "pd-balanced"
}

variable "budget_currency" {
  description = "waluta konta rozliczeniowego (musi się zgadzać z kontem, inaczej API odrzuci budżet)"
  type        = string
  default     = "PLN"
}

variable "budget_alerts" {
  description = "progi alarmów w walucie budżetu; kwota budżetu = najwyższy próg"
  type        = list(number)
  default     = [20, 50, 80]
}
