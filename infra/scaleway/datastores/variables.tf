variable "project_id" {
  description = "Scaleway project."
  type        = string
}

variable "region" {
  description = "Scaleway region (must contain the cluster's zone)."
  type        = string
  default     = "fr-par"
}

variable "name" {
  description = "Prefix for resource names."
  type        = string
  default     = "ochocast"
}

variable "private_network_id" {
  description = "Output private_network_id of ../cluster."
  type        = string
}

variable "environments" {
  description = "One database, one user, four buckets and one storage key per environment."
  type        = list(string)
  default     = ["staging", "production"]

  # The name goes into database names (no "-") and bucket names (no "_").
  validation {
    condition     = length(var.environments) > 0 && alltrue([for e in var.environments : can(regex("^[a-z][a-z0-9]*$", e))])
    error_message = "environments must be lowercase letters and digits, starting with a letter (e.g. staging, prod2)."
  }
}

variable "public_urls" {
  description = "Public URL of each environment, allowed by the buckets' CORS rules. Example: { production = \"https://live.example.org\" }"
  type        = map(string)

  validation {
    condition     = alltrue([for v in values(var.public_urls) : can(regex("^https?://[^/]+$", v))])
    error_message = "public_urls values must look like https://host (no path, no trailing slash)."
  }
}

variable "bucket_prefix" {
  description = "Bucket names are <prefix>-<environment>-<purpose>, at most 63 characters. Bucket names are global: pick something unique."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.bucket_prefix))
    error_message = "bucket_prefix must be lowercase letters, digits and dashes, starting with a letter or digit."
  }
}

variable "db_node_type" {
  description = "Managed PostgreSQL node type. DB-DEV-* types have no SLA: fine for staging only."
  type        = string
  default     = "DB-PRO2-XXS"
}

variable "db_high_availability" {
  description = "Standby node with automatic failover (doubles the database cost). false only for staging."
  type        = bool
  default     = true
}

variable "db_volume_gb" {
  type    = number
  default = 10
}

variable "db_backup_retention_days" {
  description = "Daily automatic backups kept this many days. Test a restore at least once."
  type        = number
  default     = 14
}

variable "force_destroy" {
  description = "true deletes every file of the media buckets when they are destroyed. Keep false; a person sets true only in the plan that tears an environment down (../README.md, Tear down)."
  type        = bool
  default     = false
}
