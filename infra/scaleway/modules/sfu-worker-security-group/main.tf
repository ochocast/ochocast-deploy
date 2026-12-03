# a Scaleway security group for on-demand SFU
# worker Instances, with a bounded direct ICE/UDP range.
#
# Default policy is drop inbound / accept outbound. Only the control-plane
# signaling port is restricted to the cluster egress CIDRs. Direct WebRTC media
# is limited to the exact Pion range configured in the worker runtime.
resource "scaleway_instance_security_group" "sfu_worker" {
  name = var.name
  tags = var.tags

  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"

  # Control-plane -> worker HTTP/signaling (WHIP/viewer proxy, registration).
  # One rule per node: the control plane pod leaves through the public IP of whichever node runs it.
  dynamic "inbound_rule" {
    for_each = toset(var.controlplane_source_cidrs)
    content {
      action   = "accept"
      protocol = "TCP"
      port     = var.signaling_port
      ip_range = inbound_rule.value
    }
  }

  # Backend and control plane -> the recorder next to the SFU on the worker (signed requests).
  dynamic "inbound_rule" {
    for_each = toset(var.controlplane_source_cidrs)
    content {
      action   = "accept"
      protocol = "TCP"
      port     = var.recorder_port
      ip_range = inbound_rule.value
    }
  }

  dynamic "inbound_rule" {
    for_each = var.enable_direct_udp_ingress ? [1] : []
    content {
      action     = "accept"
      protocol   = "UDP"
      port_range = "${var.direct_udp_min_port}-${var.direct_udp_max_port}"
      ip_range   = "0.0.0.0/0"
    }
  }

  # TURN (only when workers self-host a TURN server).
  dynamic "inbound_rule" {
    for_each = var.enable_turn_ingress ? [3478] : []
    content {
      action   = "accept"
      protocol = "UDP"
      port     = 3478
      ip_range = "0.0.0.0/0"
    }
  }
  dynamic "inbound_rule" {
    for_each = var.enable_turn_ingress ? [3478] : []
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 3478
      ip_range = "0.0.0.0/0"
    }
  }
  dynamic "inbound_rule" {
    for_each = var.enable_turn_ingress ? [5349] : []
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 5349
      ip_range = "0.0.0.0/0"
    }
  }
}
