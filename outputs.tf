output "instance_name" {
  value = google_compute_instance.rmm.name
}

output "zone" {
  value = var.zone
}

output "project_id" {
  value = var.project_id
}

output "public_ip" {
  value = var.public_ip ? google_compute_address.rmm[0].address : ""
}

output "internal_ip" {
  value = google_compute_instance.rmm.network_interface[0].network_ip
}

output "gui_url" {
  value = var.public_ip ? "https://${google_compute_address.rmm[0].address}/" : "https://${google_compute_instance.rmm.network_interface[0].network_ip}/"
}

output "web_console_public" {
  value = var.public_ip && (length(var.admin_cidrs) > 0 || var.open_web_console)
}

output "web_console_open" {
  value = var.public_ip && var.open_web_console
}

output "iap_tunnel_command" {
  value = "gcloud compute start-iap-tunnel ${google_compute_instance.rmm.name} 443 --local-host-port=localhost:8443 --zone=${var.zone} --project=${var.project_id}"
}

output "admin_password_secret" {
  value = google_secret_manager_secret.admin_password.secret_id
}

output "admin_password_command" {
  value = "gcloud secrets versions access latest --secret=${google_secret_manager_secret.admin_password.secret_id} --project=${var.project_id}"
}

output "ssh_command" {
  value = "gcloud compute ssh ${google_compute_instance.rmm.name} --zone=${var.zone} --project=${var.project_id} --tunnel-through-iap"
}

output "use_case" {
  value = var.use_case
}

output "dr_disk_gb" {
  value = local.dr ? var.dr_disk_gb : 0
}

output "autoprovision_sa_email" {
  value = var.create_autoprovision_sa ? google_service_account.autoprovision[0].email : ""
}

output "autoprovision_projects" {
  value = sort(tolist(local.ap_projects))
}

output "autoprovision_key_secret" {
  value = var.create_autoprovision_sa ? google_secret_manager_secret.autoprovision_key[0].secret_id : ""
}

output "autoprovision_key_path_on_rmm" {
  value = var.create_autoprovision_sa ? "/root/rackware-gcp-autoprovision.json" : ""
}
