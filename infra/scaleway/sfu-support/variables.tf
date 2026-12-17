variable "project_id" {
  description = "Project for the SFU workers, their security group and coturn. Not the cluster's: the control plane key can delete any Instance in it."
  type        = string
}

variable "zone" {
  type    = string
  default = "fr-par-1"
}

variable "name" {
  type    = string
  default = "ochocast"
}

variable "environment" {
  description = "Apply once per environment, each in its own state (see README, 'SFU support')."
  type        = string
  default     = "production"
}

variable "controlplane_source_cidrs" {
  description = "Public address of every cluster node, as /32 (output ingress_ips of ../cluster). Only they may reach the workers' signaling and recorder ports. Re-apply when nodes change."
  type        = list(string)
}

variable "recorder_port" {
  description = "Must match sfu.scaleway.recorderPort in the chart."
  type        = number
  default     = 8083
}

variable "worker_udp_min_port" {
  description = "Must match sfu.scaleway.iceUdpPortMin in the chart."
  type        = number
  default     = 50000
}

variable "worker_udp_max_port" {
  description = "Must match sfu.scaleway.iceUdpPortMax in the chart."
  type        = number
  default     = 50100
}

variable "dns_zone" {
  description = "Scaleway DNS zone for the TURN record (e.g. example.org). Empty = no record, TURN is reached by IP."
  type        = string
  default     = ""
}

variable "turn_dns_name" {
  description = "Record name in dns_zone. Use a different one per environment, e.g. turn-staging."
  type        = string
  default     = "turn"
}

variable "turn_username" {
  type    = string
  default = "ochocast"
}

variable "turn_instance_type" {
  # Not STARDUST1-S: often out of stock in fr-par-1 and limited to one per project by default quota, so
  # a second environment (staging + production) fails to apply.
  description = "TURN is network-bound; a small type is enough to start."
  type        = string
  default     = "DEV1-S"
}

variable "turn_admin_cidrs" {
  description = "Addresses allowed to SSH to the relay. Empty = no SSH."
  type        = list(string)
  default     = []
}

variable "turn_relay_min_port" {
  type    = number
  default = 49160
}

variable "turn_relay_max_port" {
  type    = number
  default = 49260
}
