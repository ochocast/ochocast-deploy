variable "project_id" {
  description = "Scaleway project of the queues. One project per environment isolates them: Queues credentials reach every queue of their project (README)."
  type        = string
}

variable "region" {
  description = "Scaleway region of the queues (the cluster's region)."
  type        = string
  default     = "fr-par"
}

variable "name" {
  description = "Prefix for queue and credential names."
  type        = string
  default     = "ochocast"
}

variable "environments" {
  description = "Two queues (transcode, merge), each with a dead-letter queue, and two key pairs per environment."
  type        = list(string)
  default     = ["staging", "production"]

  validation {
    condition     = length(var.environments) > 0 && alltrue([for e in var.environments : can(regex("^[a-z][a-z0-9]*$", e))])
    error_message = "environments must be lowercase letters and digits, starting with a letter (e.g. staging, prod2)."
  }
}

variable "sqs_already_activated" {
  description = "false: this module activates Queues (SQS) in the project, and a destroy deactivates it. true: Queues was activated before (console or another state), it is only read."
  type        = bool
  default     = false
}

variable "max_receive_count" {
  description = "A job handed to a worker this many times without success goes to the dead-letter queue."
  type        = number
  default     = 5

  validation {
    condition     = var.max_receive_count >= 1 && var.max_receive_count <= 1000 && floor(var.max_receive_count) == var.max_receive_count
    error_message = "max_receive_count must be an integer between 1 and 1000."
  }
}
