# Static resources for the on-demand SFU (chart sfu.mode=scaleway): the security group the
# control plane attaches to each worker VM, the control plane's API key, and one always-on coturn
# relay for viewers behind restrictive networks. Worker VMs are created by the control plane at runtime.
# Use a Scaleway project of its own: the key can create and delete any Instance in var.project_id.

terraform {
  required_version = ">= 1.6"
  # State in a Scaleway bucket: tofu init -backend-config=../backend.hcl -backend-config="key=<module>.tfstate"
  # (see ../backend.hcl.example).
  backend "s3" {}
  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = "~> 2.30"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "scaleway" {
  zone       = var.zone
  project_id = var.project_id
}

module "worker_security_group" {
  source = "../modules/sfu-worker-security-group"

  name                      = "${var.name}-${var.environment}-sfu-worker"
  tags                      = ["sfu-worker", "environment:${var.environment}"]
  controlplane_source_cidrs = var.controlplane_source_cidrs
  recorder_port             = var.recorder_port
  enable_direct_udp_ingress = true
  direct_udp_min_port       = var.worker_udp_min_port
  direct_udp_max_port       = var.worker_udp_max_port
}

resource "random_password" "turn" {
  length  = 40
  special = false
}

locals {
  turn_fqdn = var.dns_zone != "" ? "${var.turn_dns_name}.${var.dns_zone}" : scaleway_instance_ip.turn.address
  # Never give coturn the worker cleanup tags: the control plane deletes what carries them.
  turn_tags = ["coturn", "environment:${var.environment}", "managed-by:terraform", "cleanup-eligible=false"]
}

resource "scaleway_instance_security_group" "turn" {
  name                    = "${var.name}-${var.environment}-coturn"
  stateful                = true
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"

  dynamic "inbound_rule" {
    for_each = toset(var.turn_admin_cidrs)
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 22
      ip_range = inbound_rule.value
    }
  }
  inbound_rule {
    action   = "accept"
    protocol = "UDP"
    port     = 3478
    ip_range = "0.0.0.0/0"
  }
  inbound_rule {
    action   = "accept"
    protocol = "TCP"
    port     = 3478
    ip_range = "0.0.0.0/0"
  }
  inbound_rule {
    action     = "accept"
    protocol   = "UDP"
    port_range = "${var.turn_relay_min_port}-${var.turn_relay_max_port}"
    ip_range   = "0.0.0.0/0"
  }

  tags = local.turn_tags
}

resource "scaleway_instance_ip" "turn" {
  tags = local.turn_tags
}

resource "scaleway_instance_server" "turn" {
  name              = "${var.name}-${var.environment}-coturn"
  type              = var.turn_instance_type
  image             = "ubuntu_noble"
  ip_id             = scaleway_instance_ip.turn.id
  security_group_id = scaleway_instance_security_group.turn.id

  user_data = {
    cloud-init = templatefile("${path.module}/templates/coturn-cloud-init.yaml.tftpl", {
      external_ip    = scaleway_instance_ip.turn.address
      turn_fqdn      = local.turn_fqdn
      turn_username  = var.turn_username
      turn_password  = random_password.turn.result
      relay_min_port = var.turn_relay_min_port
      relay_max_port = var.turn_relay_max_port
    })
  }

  root_volume {
    size_in_gb            = 10
    volume_type           = "l_ssd"
    delete_on_termination = true
  }

  tags = local.turn_tags
}

resource "scaleway_domain_record" "turn" {
  count    = var.dns_zone != "" ? 1 : 0
  dns_zone = var.dns_zone
  name     = var.turn_dns_name
  type     = "A"
  data     = scaleway_instance_ip.turn.address
  ttl      = 300
}

# The control plane creates, tags and terminates worker Instances (local volumes, dynamic IPs):
# the Instances API is all it calls.
resource "scaleway_iam_application" "controlplane" {
  name        = "${var.name}-${var.environment}-sfu-controlplane"
  description = "Ochocast ${var.environment} SFU control plane: creates and deletes worker Instances"
}

resource "scaleway_iam_policy" "controlplane" {
  name           = "${var.name}-${var.environment}-sfu-controlplane"
  application_id = scaleway_iam_application.controlplane.id
  rule {
    project_ids          = [var.project_id]
    permission_set_names = ["InstancesFullAccess"]
  }
}

resource "scaleway_iam_api_key" "controlplane" {
  application_id     = scaleway_iam_application.controlplane.id
  default_project_id = var.project_id
  description        = "Ochocast ${var.environment} SFU control plane"

  # Scaleway sets expires_at server-side; without this every plan replaces the key.
  lifecycle {
    ignore_changes = [expires_at]
  }
}
