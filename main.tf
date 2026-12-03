# RackWare RMM 7.7 - POC deployment on Google Cloud
# Creates: the RMM VM (Rocky Linux 8, Secure Boot off) on your own or a Shared VPC subnet,
# optionally a static public IP and a Cloud NAT, the firewall rules (in the network's project),
# a VM service account, the admin password in Secret Manager, and (optionally) the service
# account + custom role RackWare uses to auto-provision target VMs in one or more projects.
# For Disaster Recovery (use_case = "dr") it also attaches an empty disk for the ZFS image pool.
# The VM installs RackWare by itself at first boot (scripts/rw-gcp-bootstrap.sh).

locals {
  apis = [ # deploy.sh enables them before Terraform runs; listed here so Terraform keeps them on
    "serviceusage.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "secretmanager.googleapis.com",
    "iap.googleapis.com",
  ]
  uid         = substr(sha1(var.project_id), 0, 6)
  tag         = "${var.name}-${local.uid}" # unique per project, also in a shared host network
  net_project = var.network_project != "" ? var.network_project : var.project_id
  ap_sa_id    = var.autoprovision_sa_id != "" ? var.autoprovision_sa_id : "${var.name}-ap"
  ap_projects = var.create_autoprovision_sa ? toset(length(var.autoprovision_projects) > 0 ? var.autoprovision_projects : [var.project_id]) : toset([])
  dr          = var.use_case == "dr"
  zfs_device  = "rw-zfs" # the guest sees it as /dev/disk/by-id/google-rw-zfs

  # From "RMM GCP Service account and Clouduser creation" (RackWare, v1.0)
  autoprovision_permissions = [
    "compute.diskTypes.get",
    "compute.disks.create",
    "compute.disks.get",
    "compute.images.get",
    "compute.images.getFromFamily",
    "compute.images.list",
    "compute.instances.attachDisk",
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.get",
    "compute.instances.getSerialPortOutput",
    "compute.instances.setMetadata",
    "compute.instances.setServiceAccount",
    "compute.instances.updateDisplayDevice",
    "compute.machineTypes.get",
    "compute.machineTypes.list",
    "compute.networks.get",
    "compute.networks.list",
    "compute.projects.get",
    "compute.regions.list",
    "compute.subnetworks.get",
    "compute.subnetworks.list",
    "compute.subnetworks.use",
    "compute.subnetworks.useExternalIp",
    "compute.zones.get",
  ]
}

resource "google_project_service" "apis" {
  for_each           = toset(local.apis)
  service            = each.value
  disable_on_destroy = false
}

resource "random_id" "suffix" {
  byte_length = 2
}

# ----------------------------------------------------------------- secrets
resource "random_password" "admin" {
  length           = 16
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 1
  override_special = "#%+-=_"
}

resource "google_secret_manager_secret" "admin_password" {
  secret_id = "${var.name}-admin-password"
  labels    = var.labels
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "admin_password" {
  secret      = google_secret_manager_secret.admin_password.id
  secret_data = random_password.admin.result
}

# Filled by deploy.sh (gcloud), so the private key never lands in the Terraform state.
resource "google_secret_manager_secret" "autoprovision_key" {
  count     = var.create_autoprovision_sa ? 1 : 0
  secret_id = "${var.name}-autoprovision-key"
  labels    = var.labels
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

# ----------------------------------------------------------------- VM identity
resource "google_service_account" "rmm_vm" {
  account_id   = "${var.name}-vm"
  display_name = "RackWare RMM VM"
  depends_on   = [google_project_service.apis]
}

# Lets the guest agent (and the customer, in Cloud Logging) see the VM logs.
resource "google_project_iam_member" "vm_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.rmm_vm.email}"
}

resource "google_secret_manager_secret_iam_member" "vm_admin_password" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.admin_password.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.rmm_vm.email}"
}

resource "google_secret_manager_secret_iam_member" "vm_autoprovision_key" {
  count     = var.create_autoprovision_sa ? 1 : 0
  project   = var.project_id
  secret_id = google_secret_manager_secret.autoprovision_key[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.rmm_vm.email}"
}

# ----------------------------------------------------------------- auto-provisioning SA
resource "google_service_account" "autoprovision" {
  count        = var.create_autoprovision_sa ? 1 : 0
  account_id   = local.ap_sa_id
  display_name = "RackWare auto-provisioning (${var.name})"
  depends_on   = [google_project_service.apis]
}

# A project custom role can only be used in its own project, so there is one per target project.
resource "google_project_iam_custom_role" "autoprovision" {
  for_each    = local.ap_projects
  project     = each.key
  role_id     = "rackwareAutoprovision_${random_id.suffix.hex}"
  title       = "RackWare Autoprovision (${var.name})"
  description = "Allow RackWare RMM ${var.name} to auto-provision target instances and their disks"
  permissions = local.autoprovision_permissions
  depends_on  = [google_project_service.apis]
}

resource "google_project_iam_member" "autoprovision_role" {
  for_each = local.ap_projects
  project  = each.key
  role     = google_project_iam_custom_role.autoprovision[each.key].id
  member   = "serviceAccount:${google_service_account.autoprovision[0].email}"
}

resource "google_project_iam_member" "autoprovision_sa_user" {
  for_each = local.ap_projects
  project  = each.key
  role     = "roles/iam.serviceAccountUser"
  member   = "serviceAccount:${google_service_account.autoprovision[0].email}"
}

# Targets on Shared VPC subnets: use the host's subnets.
resource "google_project_iam_member" "autoprovision_network_user" {
  count   = var.create_autoprovision_sa && var.network_user_project != "" ? 1 : 0
  project = var.network_user_project
  role    = "roles/compute.networkUser"
  member  = "serviceAccount:${google_service_account.autoprovision[0].email}"
}

# ----------------------------------------------------------------- network
resource "google_compute_address" "rmm" {
  count      = var.public_ip ? 1 : 0
  name       = "${var.name}-ip"
  region     = var.region
  depends_on = [google_project_service.apis]
}

# SSH and web console through Identity-Aware Proxy - no public exposure.
resource "google_compute_firewall" "iap" {
  count         = var.create_firewall ? 1 : 0
  project       = local.net_project
  name          = "${local.tag}-iap"
  network       = var.network
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = [local.tag]
  allow {
    protocol = "tcp"
    ports    = ["22", "443"]
  }
  depends_on = [google_project_service.apis]
}

resource "google_compute_firewall" "admin" {
  count         = var.create_firewall && var.public_ip && length(var.admin_cidrs) > 0 ? 1 : 0
  project       = local.net_project
  name          = "${local.tag}-admin"
  network       = var.network
  direction     = "INGRESS"
  source_ranges = var.admin_cidrs
  target_tags   = [local.tag]
  allow {
    protocol = "tcp"
    ports    = ["22", "443"]
  }
  depends_on = [google_project_service.apis]
}

# Web console open to the whole Internet (open_web_console): HTTPS only, never SSH.
resource "google_compute_firewall" "web" {
  count         = var.create_firewall && var.public_ip && var.open_web_console ? 1 : 0
  project       = local.net_project
  name          = "${local.tag}-web"
  network       = var.network
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"]
  target_tags   = [local.tag]
  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
  depends_on = [google_project_service.apis]
}

# Outbound Internet for a VM without public IP (RackWare download, OS updates).
resource "google_compute_router" "nat" {
  count   = var.create_nat ? 1 : 0
  project = local.net_project
  name    = "${local.tag}-router"
  region  = var.region
  network = var.network
}

resource "google_compute_router_nat" "nat" {
  count                              = var.create_nat ? 1 : 0
  project                            = local.net_project
  name                               = "${local.tag}-nat"
  router                             = google_compute_router.nat[0].name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = var.subnetwork == "" ? "ALL_SUBNETWORKS_ALL_IP_RANGES" : "LIST_OF_SUBNETWORKS"
  dynamic "subnetwork" {
    for_each = var.subnetwork == "" ? [] : [var.subnetwork]
    content {
      name                    = subnetwork.value
      source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
    }
  }
}

# ----------------------------------------------------------------- DR image disk
# Disaster Recovery only: an empty raw disk that the RackWare installer adds to its ZFS pool
# (rwzpool, /srv/images) to store the source images. RackWare sizes it at the total used space
# of the protected servers. Migration needs no extra disk.
resource "google_compute_disk" "zfs" {
  count      = local.dr ? 1 : 0
  name       = "${var.name}-zfs"
  zone       = var.zone
  size       = var.dr_disk_gb
  type       = var.disk_type
  labels     = var.labels
  depends_on = [google_project_service.apis]

  lifecycle {
    precondition {
      condition     = var.dr_disk_gb >= 10
      error_message = "use_case = \"dr\" needs dr_disk_gb: the total used space of the POC source servers, in GB (10 or more)."
    }
  }
}

# ----------------------------------------------------------------- the RMM VM
resource "google_compute_instance" "rmm" {
  name                      = var.name
  machine_type              = var.machine_type
  zone                      = var.zone
  tags                      = [local.tag]
  labels                    = var.labels
  allow_stopping_for_update = true
  deletion_protection       = false

  boot_disk {
    initialize_params {
      image  = "rocky-linux-cloud/rocky-linux-8"
      size   = var.disk_size_gb
      type   = var.disk_type
      labels = var.labels
    }
  }

  dynamic "attached_disk" {
    for_each = local.dr ? [1] : []
    content {
      source      = google_compute_disk.zfs[0].self_link
      device_name = local.zfs_device
    }
  }

  network_interface {
    network    = var.subnetwork == "" ? var.network : null
    subnetwork = var.subnetwork == "" ? null : var.subnetwork
    dynamic "access_config" {
      for_each = var.public_ip ? [1] : []
      content {
        nat_ip = google_compute_address.rmm[0].address
      }
    }
  }

  # RackWare requires Secure Boot off.
  shielded_instance_config {
    enable_secure_boot          = false
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  service_account {
    email  = google_service_account.rmm_vm.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    enable-guest-attributes = "TRUE"
    startup-script          = file("${path.module}/scripts/rw-gcp-bootstrap.sh")
    rw-install-script       = file("${path.module}/scripts/install-rmm77.sh")
    rw-installer-url        = var.installer_url
    rw-accept-eula          = var.accept_eula ? "yes" : "no"
    rw-admin-secret         = google_secret_manager_secret.admin_password.secret_id
    rw-sakey-secret         = var.create_autoprovision_sa ? google_secret_manager_secret.autoprovision_key[0].secret_id : ""
    rw-clouduser-projects   = join(",", sort(tolist(local.ap_projects)))                   # one RackWare cloud user per target project
    rw-zfs-disk             = local.dr ? "/dev/disk/by-id/google-${local.zfs_device}" : "" # DR: disk for the ZFS pool
    rw-ntp                  = "metadata.google.internal"
  }

  depends_on = [
    google_secret_manager_secret_version.admin_password,
    google_secret_manager_secret_iam_member.vm_admin_password,
    google_secret_manager_secret_iam_member.vm_autoprovision_key,
    google_compute_firewall.iap,
    google_compute_firewall.web,
    google_compute_router_nat.nat,
  ]
}
