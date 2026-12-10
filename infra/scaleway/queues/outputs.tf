# Per environment, the chart's transcoding.queue.external values, then the two Secrets it reads.

output "chart_values" {
  description = "Per environment: transcoding.queue.external.{endpoint, region, transcodeQueueUrl, mergeQueueUrl, renderQueueUrl} of the chart."
  value = {
    for e in var.environments : e => {
      endpoint          = local.sqs_endpoint
      region            = var.region
      transcodeQueueUrl = scaleway_mnq_sqs_queue.jobs["${e}-transcode"].url
      mergeQueueUrl     = scaleway_mnq_sqs_queue.jobs["${e}-merge"].url
      renderQueueUrl    = scaleway_mnq_sqs_queue.jobs["${e}-render"].url
    }
  }
}

output "dead_letter_queue_urls" {
  description = "Per environment: where jobs end after max_receive_count failures (transcode, merge, render)."
  value = {
    for e in var.environments : e => {
      transcode = scaleway_mnq_sqs_queue.dead_letter["${e}-transcode"].url
      merge     = scaleway_mnq_sqs_queue.dead_letter["${e}-merge"].url
      render    = scaleway_mnq_sqs_queue.dead_letter["${e}-render"].url
    }
  }
}

output "backend_keys" {
  description = "Per environment: accessKey and secretKey of the Secret named by transcoding.queue.external.existingSecret (send only)."
  value = {
    for e in var.environments : e => {
      accessKey = scaleway_mnq_sqs_credentials.backend[e].access_key
      secretKey = scaleway_mnq_sqs_credentials.backend[e].secret_key
    }
  }
  sensitive = true
}

output "relay_keys" {
  description = "Per environment: accessKey and secretKey of the Secret named by transcoding.queue.external.relayExistingSecret (receive only)."
  value = {
    for e in var.environments : e => {
      accessKey = scaleway_mnq_sqs_credentials.relay[e].access_key
      secretKey = scaleway_mnq_sqs_credentials.relay[e].secret_key
    }
  }
  sensitive = true
}
