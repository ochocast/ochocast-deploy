variable "project_id" {
  description = "Scaleway project that receives the cluster."
  type        = string
}

variable "zone" {
  description = "Scaleway zone for every node."
  type        = string
  default     = "fr-par-1"
}

variable "cluster_name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "ochocast"
}

variable "environment" {
  description = "Tag added to every resource."
  type        = string
  default     = "production"
}

variable "admin_cidrs" {
  description = "Addresses allowed to reach the Kubernetes API (6443) and the Talos API (50000): your office or VPN range, and the address tofu apply runs from. Never 0.0.0.0/0."
  type        = list(string)

  validation {
    condition     = length(var.admin_cidrs) > 0 && !contains(var.admin_cidrs, "0.0.0.0/0") && !contains(var.admin_cidrs, "::/0")
    error_message = "admin_cidrs must list at least one explicit range and must not be 0.0.0.0/0 or ::/0."
  }
}

variable "private_network_cidr" {
  description = "Private network shared by the nodes and the managed database."
  type        = string
  default     = "10.10.1.0/24"
}

variable "talos_image_id" {
  description = "Scaleway image ID of Talos Linux, imported beforehand (see README, 'Talos image')."
  type        = string
}

variable "talos_version" {
  description = "Talos version of the image, e.g. v1.11.5."
  type        = string
  default     = "v1.11.5"
}

variable "kubernetes_version" {
  description = "Kubernetes version installed by Talos. Must be supported by talos_version."
  type        = string
  default     = "1.34.0"
}

variable "cni" {
  description = "flannel (Talos default, ignores NetworkPolicy) or none (you install Cilium or Calico yourself, see README)."
  type        = string
  default     = "flannel"

  validation {
    condition     = contains(["flannel", "none"], var.cni)
    error_message = "cni must be flannel or none."
  }
}

variable "controlplane_count" {
  description = "Control plane nodes: 3 survives a node loss (production). 1 only for a test cluster."
  type        = number
  default     = 3

  validation {
    condition     = contains([1, 3, 5], var.controlplane_count)
    error_message = "controlplane_count must be 1, 3 or 5 (etcd needs an odd number)."
  }
}

variable "controlplane_type" {
  description = "Instance type of control plane nodes (they also run workloads)."
  type        = string
  default     = "DEV1-M"
}

variable "worker_count" {
  description = "Worker nodes: 2 or more, so replicated components survive a node loss. They also run the transcoding, merge and subtitle workers of every environment (README, 'Sizing')."
  type        = number
  default     = 2
}

variable "worker_type" {
  description = "Instance type of worker nodes. DEV1-XL (4 vCPU, 12 GB) fits the media workers of staging and production (README, 'Sizing'); DEV1-M is enough without transcoding."
  type        = string
  default     = "DEV1-XL"
}

variable "worker_node_labels" {
  description = "Kubernetes labels of the worker nodes. The GitOps values pin the transcoding, merge and subtitle workers to ochocast.io/media=true, off the control plane nodes."
  type        = map(string)
  default     = { "ochocast.io/media" = "true" }
}

variable "root_disk_gb" {
  description = "Root volume of each node."
  type        = number
  default     = 10
}

variable "ephemeral_disk_gb" {
  description = "Extra block volume per control plane node for the Talos EPHEMERAL partition (container images, pod data, a backend's recording uploads up to 20 GiB)."
  type        = number
  default     = 40
}

variable "worker_ephemeral_disk_gb" {
  description = "Same for each worker node: also the scratch disks of the transcoding (12 GiB) and merge (40 GiB) workers."
  type        = number
  default     = 100
}

variable "dns_zone" {
  description = "Scaleway DNS zone (e.g. example.org) for the records in dns_names. Empty = no record: create them at your DNS provider (README, step 10)."
  type        = string
  default     = ""
}

variable "dns_names" {
  description = "Names in dns_zone pointed at every node (A records), e.g. [\"live\", \"sfu\", \"staging\", \"sfu-staging\"]: each environment's host and sfu.scaleway.host. \"\" is the zone apex."
  type        = list(string)
  default     = []
}

variable "talos_install_disk" {
  description = "Disk Talos installs to (/dev/nbd1 on Scaleway block storage)."
  type        = string
  default     = "/dev/nbd1"
}
