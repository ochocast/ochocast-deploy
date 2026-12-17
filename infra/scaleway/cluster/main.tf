# Talos Linux Kubernetes cluster on Scaleway Instances.
# Traefik runs with hostNetwork on every node (see ../platform), so nodes accept 80/443 from anywhere.
# The Kubernetes and Talos APIs only accept var.admin_cidrs. NodePorts are not exposed.

locals {
  tags = [var.cluster_name, "environment:${var.environment}", "talos", "ochocast"]

  # First control plane node is the API endpoint. With several control planes, put a load
  # balancer or a DNS name in front and change this endpoint before the first apply.
  endpoint_ip = scaleway_instance_ip.controlplane[0].address

  # Talos puts EPHEMERAL (/var: images, pod data, etcd) on the system disk unless told otherwise, which
  # leaves the extra volume unused and ~5 GB per node. Select the extra volume by its Scaleway ID: a
  # looser match (!system_disk, size) could pick a volume the CSI driver attached.
  ephemeral_patch = { for k, ids in {
    controlplane = scaleway_block_volume.controlplane_ephemeral[*].id
    worker       = scaleway_block_volume.worker_ephemeral[*].id
    } : k => [for id in ids : yamlencode({
      apiVersion = "v1alpha1"
      kind       = "VolumeConfig"
      name       = "EPHEMERAL"
      provisioning = { diskSelector = {
        match = "'/dev/disk/by-id/scsi-0SCW_sbs_volume-${element(split("/", id), 1)}' in disk.symlinks"
      } }
  })] }

  common_patch = {
    machine = {
      install = { disk = var.talos_install_disk, wipe = true }
      network = { interfaces = [{ interface = "eth0", dhcp = true }] }
    }
    # Flannel otherwise takes the default-route interface (public IP) for VXLAN, which the security
    # groups drop: pods on different nodes, DNS included, could not reach each other.
    cluster = {
      none = { network = { cni = { name = "none" } } }
      flannel = { network = { cni = { name = "flannel", flannel = {
        extraArgs = ["--iface-can-reach=${cidrhost(var.private_network_cidr, 1)}"]
      } } } }
    }[var.cni]
  }
}

resource "scaleway_vpc_private_network" "main" {
  name = "${var.cluster_name}-network"
  ipv4_subnet {
    subnet = var.private_network_cidr
  }
  tags = local.tags
}

resource "scaleway_instance_security_group" "controlplane" {
  name                    = "${var.cluster_name}-controlplane"
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"

  dynamic "inbound_rule" {
    for_each = var.admin_cidrs
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 6443
      ip_range = inbound_rule.value
    }
  }
  dynamic "inbound_rule" {
    for_each = var.admin_cidrs
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 50000
      ip_range = inbound_rule.value
    }
  }
  inbound_rule {
    action   = "accept"
    protocol = "TCP"
    port     = 80
    ip_range = "0.0.0.0/0"
  }
  inbound_rule {
    action   = "accept"
    protocol = "TCP"
    port     = 443
    ip_range = "0.0.0.0/0"
  }
  # Node-to-node traffic (etcd, kubelet, trustd, overlay) stays on the private network.
  inbound_rule {
    action   = "accept"
    protocol = "ANY"
    ip_range = var.private_network_cidr
  }

  tags = concat(local.tags, ["controlplane"])
}

resource "scaleway_instance_security_group" "worker" {
  name                    = "${var.cluster_name}-worker"
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"

  dynamic "inbound_rule" {
    for_each = var.admin_cidrs
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 50000
      ip_range = inbound_rule.value
    }
  }
  inbound_rule {
    action   = "accept"
    protocol = "TCP"
    port     = 80
    ip_range = "0.0.0.0/0"
  }
  inbound_rule {
    action   = "accept"
    protocol = "TCP"
    port     = 443
    ip_range = "0.0.0.0/0"
  }
  inbound_rule {
    action   = "accept"
    protocol = "ANY"
    ip_range = var.private_network_cidr
  }

  tags = concat(local.tags, ["worker"])
}

resource "scaleway_instance_ip" "controlplane" {
  count = var.controlplane_count
}

resource "scaleway_instance_ip" "worker" {
  count = var.worker_count
}

resource "scaleway_block_volume" "controlplane_ephemeral" {
  count      = var.controlplane_count
  name       = "${var.cluster_name}-controlplane-${count.index + 1}-ephemeral"
  iops       = 5000
  size_in_gb = var.ephemeral_disk_gb
  tags       = local.tags
}

resource "scaleway_block_volume" "worker_ephemeral" {
  count      = var.worker_count
  name       = "${var.cluster_name}-worker-${count.index + 1}-ephemeral"
  iops       = 5000
  size_in_gb = var.worker_ephemeral_disk_gb
  tags       = local.tags
}

resource "scaleway_instance_server" "controlplane" {
  count             = var.controlplane_count
  name              = "${var.cluster_name}-controlplane-${count.index + 1}"
  type              = var.controlplane_type
  image             = var.talos_image_id
  ip_id             = scaleway_instance_ip.controlplane[count.index].id
  security_group_id = scaleway_instance_security_group.controlplane.id

  root_volume {
    size_in_gb            = var.root_disk_gb
    delete_on_termination = true
  }
  additional_volume_ids = [scaleway_block_volume.controlplane_ephemeral[count.index].id]
  # The Scaleway CSI driver attaches PersistentVolumes to the server: without this, every apply
  # would detach them (Prometheus, Grafana, Alertmanager data) from under running pods.
  lifecycle {
    ignore_changes = [additional_volume_ids]
  }

  private_network {
    pn_id = scaleway_vpc_private_network.main.id
  }

  tags = concat(local.tags, ["controlplane"])
}

resource "scaleway_instance_server" "worker" {
  count             = var.worker_count
  name              = "${var.cluster_name}-worker-${count.index + 1}"
  type              = var.worker_type
  image             = var.talos_image_id
  ip_id             = scaleway_instance_ip.worker[count.index].id
  security_group_id = scaleway_instance_security_group.worker.id

  root_volume {
    size_in_gb            = var.root_disk_gb
    delete_on_termination = true
  }
  additional_volume_ids = [scaleway_block_volume.worker_ephemeral[count.index].id]
  # The Scaleway CSI driver attaches PersistentVolumes to the server: without this, every apply
  # would detach them (Prometheus, Grafana, Alertmanager data) from under running pods.
  lifecycle {
    ignore_changes = [additional_volume_ids]
  }

  private_network {
    pn_id = scaleway_vpc_private_network.main.id
  }

  tags = concat(local.tags, ["worker"])
}

resource "talos_machine_secrets" "this" {
  talos_version = var.talos_version
}

data "talos_machine_configuration" "controlplane" {
  cluster_name       = var.cluster_name
  machine_type       = "controlplane"
  cluster_endpoint   = "https://${local.endpoint_ip}:6443"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version

  config_patches = [
    yamlencode(local.common_patch),
    yamlencode({
      cluster = {
        allowSchedulingOnControlPlanes = true
        # etcd otherwise advertises the public IP for peer traffic, which the security groups drop:
        # the other control planes never join and etcd runs on one member.
        etcd = { advertisedSubnets = [var.private_network_cidr] }
        apiServer = {
          certSANs = concat(["127.0.0.1"], scaleway_instance_ip.controlplane[*].address)
        }
      }
    }),
  ]
}

data "talos_machine_configuration" "worker" {
  cluster_name       = var.cluster_name
  machine_type       = "worker"
  cluster_endpoint   = "https://${local.endpoint_ip}:6443"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version
  config_patches = [
    yamlencode(local.common_patch),
    # Labels the media workers select (transcoding.worker.nodeSelector and the like in ../gitops).
    yamlencode({ machine = { nodeLabels = var.worker_node_labels } }),
  ]
}

resource "talos_machine_configuration_apply" "controlplane" {
  count                       = var.controlplane_count
  depends_on                  = [scaleway_instance_server.controlplane]
  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.controlplane.machine_configuration
  config_patches              = [local.ephemeral_patch.controlplane[count.index]]
  node                        = scaleway_instance_ip.controlplane[count.index].address
  endpoint                    = scaleway_instance_ip.controlplane[count.index].address
}

resource "talos_machine_bootstrap" "this" {
  depends_on           = [talos_machine_configuration_apply.controlplane]
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.endpoint_ip
  endpoint             = local.endpoint_ip
}

# Workers get their configuration as soon as they boot, while the control plane bootstraps: Talos
# workers wait for the API server and join when it answers (Talos applies every node's configuration
# before the bootstrap in its own guide). Before, they waited for the bootstrap to finish.
resource "talos_machine_configuration_apply" "worker" {
  count                       = var.worker_count
  depends_on                  = [scaleway_instance_server.worker]
  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.worker.machine_configuration
  config_patches              = [local.ephemeral_patch.worker[count.index]]
  node                        = scaleway_instance_ip.worker[count.index].address
  endpoint                    = scaleway_instance_ip.worker[count.index].address
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on           = [talos_machine_bootstrap.this]
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.endpoint_ip
  endpoint             = local.endpoint_ip
}

# Optional: each environment's site and SFU names pointed at every node (Traefik serves 80/443 on
# all of them). Keys use the node's position, known before the addresses are.
locals {
  ingress_ips = concat(scaleway_instance_ip.controlplane[*].address, scaleway_instance_ip.worker[*].address)
  dns_records = var.dns_zone == "" ? {} : {
    for pair in setproduct(var.dns_names, range(var.controlplane_count + var.worker_count)) :
    "${pair[0]}/${pair[1]}" => { name = pair[0], node = pair[1] }
  }
}

resource "scaleway_domain_record" "ingress" {
  for_each = local.dns_records
  dns_zone = var.dns_zone
  name     = each.value.name
  type     = "A"
  data     = local.ingress_ips[each.value.node]
  ttl      = 300
}

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = scaleway_instance_ip.controlplane[*].address
  nodes                = concat(scaleway_instance_ip.controlplane[*].address, scaleway_instance_ip.worker[*].address)
}
