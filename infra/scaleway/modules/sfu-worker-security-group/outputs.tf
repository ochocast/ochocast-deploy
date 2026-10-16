output "security_group_id" {
  description = "ID of the SFU worker security group. Promote to the control-plane as SFU_WORKER_SECURITY_GROUP_ID so the Scaleway adapter attaches new workers to it."
  value       = scaleway_instance_security_group.sfu_worker.id
}
