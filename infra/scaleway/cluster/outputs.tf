output "controlplane_ips" {
  description = "Public IPs of the control plane nodes (Kubernetes API on :6443)."
  value       = scaleway_instance_ip.controlplane[*].address
}

output "worker_ips" {
  description = "Public IPs of the worker nodes."
  value       = scaleway_instance_ip.worker[*].address
}

output "ingress_ips" {
  description = "Point your DNS records here (or set dns_zone and dns_names): every node serves 80/443 through Traefik."
  value       = local.ingress_ips
}

output "dns_records" {
  description = "Names created in dns_zone (empty without dns_zone)."
  value       = distinct([for r in scaleway_domain_record.ingress : r.fqdn])
}

output "node_cidrs" {
  description = "Same addresses as /32, for controlplane_source_cidrs in ../sfu-support."
  value       = [for ip in concat(scaleway_instance_ip.controlplane[*].address, scaleway_instance_ip.worker[*].address) : "${ip}/32"]
}

output "private_network_id" {
  description = "Pass to ../datastores so the database is reachable from the nodes only."
  value       = scaleway_vpc_private_network.main.id
}

# Write these to files outside the repository, e.g.
#   tofu output -raw kubeconfig > ~/.kube/ochocast.yaml && chmod 600 ~/.kube/ochocast.yaml
output "kubeconfig" {
  value     = talos_cluster_kubeconfig.this.kubeconfig_raw
  sensitive = true
}

output "talosconfig" {
  value     = data.talos_client_configuration.this.talos_config
  sensitive = true
}
