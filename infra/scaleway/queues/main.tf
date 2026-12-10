# Scaleway Queues (SQS API) for the chart's transcoding, merge and montage render workers
# (transcoding.queue.mode=external): per environment, a transcode, a merge and a render queue, each with
# a dead-letter queue, a key pair for the backend that may only send, and one for the relays next
# to the workers that may only receive (and delete what they received).
# The workers run in the cluster and pull their jobs (charts/ochocast/files/queue-relay.py): no
# serverless container or trigger is needed.

locals {
  purposes = ["transcode", "merge", "render"]
  queues = {
    for pair in setproduct(var.environments, local.purposes) :
    "${pair[0]}-${pair[1]}" => { environment = pair[0], purpose = pair[1] }
  }

  # Above a job's deadline (55 minutes, the chart's relay holds a job that long), so a job is never
  # handed to two workers at once. The chart refuses less (transcoding.queue.external).
  visibility_timeout_seconds = 3900

  sqs_endpoint   = var.sqs_already_activated ? one(data.scaleway_mnq_sqs.existing[*].endpoint) : one(scaleway_mnq_sqs.main[*].endpoint)
  sqs_project_id = var.sqs_already_activated ? one(data.scaleway_mnq_sqs.existing[*].project_id) : one(scaleway_mnq_sqs.main[*].project_id)
}

# Queues (SQS) is activated once per project and region. Deactivating it (destroying this
# resource) removes every queue of the project, other applications' included.
resource "scaleway_mnq_sqs" "main" {
  count      = var.sqs_already_activated ? 0 : 1
  project_id = var.project_id
  region     = var.region
}

data "scaleway_mnq_sqs" "existing" {
  count      = var.sqs_already_activated ? 1 : 0
  project_id = var.project_id
  region     = var.region
}

# Only Terraform uses this key: it creates and changes the queues. It never leaves the state.
resource "scaleway_mnq_sqs_credentials" "manager" {
  project_id = local.sqs_project_id
  region     = var.region
  name       = "${var.name}-terraform"
  permissions {
    can_manage  = true
    can_publish = false
    can_receive = false
  }
}

# The backend sends jobs (SendMessage) and nothing else.
resource "scaleway_mnq_sqs_credentials" "backend" {
  for_each   = toset(var.environments)
  project_id = local.sqs_project_id
  region     = var.region
  name       = "${var.name}-${each.key}-backend"
  permissions {
    can_manage  = false
    can_publish = true
    can_receive = false
  }
}

# The relays receive jobs, delete them once done and hide a failed one for a minute.
resource "scaleway_mnq_sqs_credentials" "relay" {
  for_each   = toset(var.environments)
  project_id = local.sqs_project_id
  region     = var.region
  name       = "${var.name}-${each.key}-relay"
  permissions {
    can_manage  = false
    can_publish = false
    can_receive = true
  }
}

resource "scaleway_mnq_sqs_queue" "dead_letter" {
  for_each                   = local.queues
  project_id                 = local.sqs_project_id
  region                     = var.region
  name                       = "${var.name}-${each.key}-dead"
  sqs_endpoint               = local.sqs_endpoint
  access_key                 = scaleway_mnq_sqs_credentials.manager.access_key
  secret_key                 = scaleway_mnq_sqs_credentials.manager.secret_key
  fifo_queue                 = false
  visibility_timeout_seconds = local.visibility_timeout_seconds
  # Failed jobs stay 14 days (the maximum) for someone to look at.
  message_max_age  = 1209600
  message_max_size = 65536
}

resource "scaleway_mnq_sqs_queue" "jobs" {
  for_each                   = local.queues
  project_id                 = local.sqs_project_id
  region                     = var.region
  name                       = "${var.name}-${each.key}"
  sqs_endpoint               = local.sqs_endpoint
  access_key                 = scaleway_mnq_sqs_credentials.manager.access_key
  secret_key                 = scaleway_mnq_sqs_credentials.manager.secret_key
  fifo_queue                 = false
  visibility_timeout_seconds = local.visibility_timeout_seconds
  # The relays long-poll 20 seconds: few requests while idle.
  receive_wait_time_seconds = 20
  message_max_age           = 604800
  message_max_size          = 65536

  dead_letter_queue {
    id                = scaleway_mnq_sqs_queue.dead_letter[each.key].id
    max_receive_count = var.max_receive_count
  }

  lifecycle {
    precondition {
      condition     = length("${var.name}-${each.key}-dead") <= 80
      error_message = "Queue name ${var.name}-${each.key}-dead is longer than 80 characters: shorten name or the environment."
    }
  }
}
