output "server_internal_ip" { value = google_compute_instance.server.network_interface[0].network_ip }
output "generator_internal_ip" { value = google_compute_instance.generator.network_interface[0].network_ip }
output "bucket" { value = google_storage_bucket.results.name }

# plik konfiguracyjny skryptów gcp_*.sh: terraform output -raw env_file > gcp.env  (robi to gcp_up.sh)
output "env_file" {
  value = <<-EOT
    PROJECT=${var.project_id}
    REGION=${var.region}
    ZONE=${var.zone}
    NAME=${var.name}
    SERVER_NAME=${google_compute_instance.server.name}
    GEN_NAME=${google_compute_instance.generator.name}
    SERVER_IP=${google_compute_instance.server.network_interface[0].network_ip}
    BUCKET=${google_storage_bucket.results.name}
  EOT
}
