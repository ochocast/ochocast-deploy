variable "name" {
  type        = string
  description = "Name of the SFU worker security group."
  default     = "sfu-worker"
}

variable "tags" {
  type        = list(string)
  description = "Billing/cleanup tags applied to the security group."
  default     = []
}

variable "signaling_port" {
  type        = number
  description = "TCP port the SFU worker exposes for HTTP/signaling (SERVER_URL), proxied by the control-plane."
  default     = 8090
}

variable "recorder_port" {
  type        = number
  description = "TCP port of the recorder on each worker, called from the same addresses as the signaling port."
  default     = 8083
}

variable "controlplane_source_cidrs" {
  type        = list(string)
  description = <<-EOT
    CIDRs allowed to reach the worker signaling port: the public egress address of
    every cluster node that may run the control plane (one /32 per node).
  EOT

  validation {
    condition     = length(var.controlplane_source_cidrs) > 0 && !contains(var.controlplane_source_cidrs, "0.0.0.0/0")
    error_message = "controlplane_source_cidrs must list the cluster nodes' addresses, never 0.0.0.0/0."
  }
}

variable "enable_turn_ingress" {
  type        = bool
  description = <<-EOT
    Open TURN ports (3478 TCP/UDP, 5349 TCP) to 0.0.0.0/0 for workers that
    self-host a TURN server. First-stage default is off: TURN config is injected
    at runtime and TURN may be an external/managed service.
  EOT
  default     = false
}

variable "enable_direct_udp_ingress" {
  type        = bool
  description = "Open the bounded Pion ICE/UDP media range to WebRTC peers."
  default     = false
}

variable "direct_udp_min_port" {
  type        = number
  description = "First UDP port allocated by Pion for direct ICE candidates."
  default     = 50000

  validation {
    condition     = var.direct_udp_min_port >= 1024 && var.direct_udp_min_port <= 65535
    error_message = "direct_udp_min_port must be between 1024 and 65535."
  }
}

variable "direct_udp_max_port" {
  type        = number
  description = "Last UDP port allocated by Pion for direct ICE candidates."
  default     = 50100

  validation {
    condition     = var.direct_udp_max_port >= var.direct_udp_min_port && var.direct_udp_max_port <= 65535
    error_message = "direct_udp_max_port must be greater than or equal to direct_udp_min_port and at most 65535."
  }
}
