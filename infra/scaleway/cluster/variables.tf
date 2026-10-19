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
  description = "Worker nodes: 2 or more, so replicated components survive a node loss."
  type        = number
  default     = 2
}

variable "worker_type" {
  description = "Instance type of worker nodes."
  type        = string
  default     = "DEV1-M"
}

variable "root_disk_gb" {
  description = "Root volume of each node."
  type        = number
  default     = 10
}

variable "ephemeral_disk_gb" {
  description = "Extra block volume per node for the Talos EPHEMERAL partition (container images, pod data)."
  type        = number
  default     = 25
}

variable "talos_install_disk" {
  description = "Disk Talos installs to (/dev/nbd1 on Scaleway block storage)."
  type        = string
  default     = "/dev/nbd1"
}
