output "worker_security_group_id" {
  description = "For sfu.scaleway.workerSecurityGroupId (raw UUID, without the zone prefix)."
  value       = element(split("/", module.worker_security_group.security_group_id), length(split("/", module.worker_security_group.security_group_id)) - 1)
}

output "turn_server" {
  description = "TURN_SERVER value for the control plane Secret."
  value       = "turn:${local.turn_fqdn}:3478?transport=udp,turn:${local.turn_fqdn}:3478?transport=tcp"
}

output "turn_username" {
  value = var.turn_username
}

output "turn_password" {
  description = "TURN_PASSWORD for the control plane Secret."
  value       = random_password.turn.result
  sensitive   = true
}

output "scw_default_project_id" {
  description = "SCW_DEFAULT_PROJECT_ID for the control plane Secret: workers are created here, next to their security group."
  value       = var.project_id
}

output "scw_access_key" {
  description = "SCW_ACCESS_KEY for the control plane Secret."
  value       = scaleway_iam_api_key.controlplane.access_key
}

output "scw_secret_key" {
  description = "SCW_SECRET_KEY for the control plane Secret."
  value       = scaleway_iam_api_key.controlplane.secret_key
  sensitive   = true
}
