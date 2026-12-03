# The setup wizard (bash deploy.sh) writes terraform.tfvars. To deploy without the wizard,
# copy terraform.tfvars.example to terraform.tfvars, edit it, and run: bash deploy.sh apply

variable "project_id" {
  description = "GCP project where the RMM VM is created."
  type        = string
}

variable "accept_eula" {
  description = "Set to true to accept the RackWare EULA and the Microsoft ADK license (texts in licenses/)."
  type        = bool
  default     = false
  validation {
    condition     = var.accept_eula
    error_message = "Read licenses/RackWare_EULA.txt and licenses/Microsoft_ADK_License.txt, then set accept_eula = true."
  }
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "zone" {
  type    = string
  default = "us-central1-a"
}

variable "name" {
  description = "Name of the RMM VM (also the prefix of the other resources). 4-26 characters."
  type        = string
  default     = "rackware-rmm"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,24}[a-z0-9]$", var.name))
    error_message = "name must be 4-26 characters: lowercase letters, digits and '-', starting with a letter."
  }
}

variable "machine_type" {
  description = "POC sizing: 4 vCPU / 16 GB."
  type        = string
  default     = "e2-standard-4"
}

variable "disk_size_gb" {
  type    = number
  default = 200
}

variable "disk_type" {
  type    = string
  default = "pd-balanced"
}

# ----------------------------------------------------------------- use case
variable "use_case" {
  description = "\"migration\" (no extra disk) or \"dr\" (Disaster Recovery: an extra disk holds the source images in the RMM's ZFS pool)."
  type        = string
  default     = "migration"
  validation {
    condition     = contains(["migration", "dr"], var.use_case)
    error_message = "use_case must be \"migration\" or \"dr\"."
  }
}

variable "dr_disk_gb" {
  description = "DR only: size in GB of the extra disk for the ZFS image pool = total used space of the POC source servers (RackWare sizing rule)."
  type        = number
  default     = 0
  validation {
    condition     = var.dr_disk_gb == 0 || (var.dr_disk_gb >= 10 && var.dr_disk_gb <= 65536 && floor(var.dr_disk_gb) == var.dr_disk_gb)
    error_message = "dr_disk_gb must be a whole number of GB between 10 and 65536."
  }
}

# ----------------------------------------------------------------- network
variable "network" {
  description = "VPC network: a name in project_id, or a full path (projects/HOST/global/networks/NAME) for a Shared VPC."
  type        = string
  default     = "default"
}

variable "subnetwork" {
  description = "Subnet: full path projects/P/regions/R/subnetworks/S (required for a Shared VPC). Empty = auto-mode network."
  type        = string
  default     = ""
}

variable "network_project" {
  description = "Project that owns the network (the Shared VPC host). Empty = project_id. Firewall rules and Cloud NAT go there."
  type        = string
  default     = ""
}

variable "public_ip" {
  description = "Give the RMM a static public IP. false = private only (IAP tunnel, VPN, Interconnect)."
  type        = bool
  default     = true
}

variable "admin_cidrs" {
  description = "Public IP ranges allowed to reach the web console (443) and SSH (22), e.g. [\"203.0.113.10/32\"]. Only used with public_ip."
  type        = list(string)
  default     = []
}

variable "open_web_console" {
  description = "Open the web console (TCP 443 only) to the whole Internet (0.0.0.0/0), like RackWare's Marketplace RMM. SSH stays limited to IAP and admin_cidrs. Only used with public_ip."
  type        = bool
  default     = false
}

variable "create_firewall" {
  description = "Create the firewall rules (IAP range and admin_cidrs). false = the network team creates them."
  type        = bool
  default     = true
}

variable "create_nat" {
  description = "Create a Cloud NAT for the subnet so a VM without public IP can download RackWare and OS updates."
  type        = bool
  default     = false
}

# ----------------------------------------------------------------- auto-provisioning
variable "create_autoprovision_sa" {
  description = "Create the service account + custom role RackWare uses to create target VMs."
  type        = bool
  default     = true
}

variable "autoprovision_projects" {
  description = "Projects where RackWare may create target VMs. Empty = project_id."
  type        = list(string)
  default     = []
}

variable "network_user_project" {
  description = "Shared VPC host project where the auto-provisioning account gets Compute Network User (targets on shared subnets). Empty = none."
  type        = string
  default     = ""
}

variable "autoprovision_sa_id" {
  description = "Account ID of the auto-provisioning service account. Empty = <name>-ap."
  type        = string
  default     = ""
}

# ----------------------------------------------------------------- release
variable "installer_url" {
  description = "RackWare installer download link, as sent by RackWare (ftp://<user>:<password>@ftp.rackwareinc.com/.../rackware-v7.7.x-x86_64.sh). The wizard asks for it."
  type        = string
  sensitive   = true
}

variable "installer_version" {
  description = "Informational: RMM version of installer_url."
  type        = string
  default     = ""
}

variable "labels" {
  type    = map(string)
  default = { app = "rackware-rmm", purpose = "poc" }
}
