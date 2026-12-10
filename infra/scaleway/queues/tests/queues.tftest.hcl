# tofu test (no credentials: the provider is mocked)
mock_provider "scaleway" {
  mock_resource "scaleway_mnq_sqs" {
    defaults = { endpoint = "https://sqs.mnq.fr-par.scaleway.com" }
  }
  mock_data "scaleway_mnq_sqs" {
    defaults = { endpoint = "https://sqs.mnq.fr-par.scaleway.com" }
  }
}

variables {
  project_id = "00000000-0000-0000-0000-000000000000"
}

run "example_is_accepted" {
  command = plan
  assert {
    condition     = length(scaleway_mnq_sqs_queue.jobs) == 6 && length(scaleway_mnq_sqs_queue.dead_letter) == 6
    error_message = "two environments need a transcode, a merge and a render queue each, each with a dead-letter queue"
  }
  assert {
    condition     = length(scaleway_mnq_sqs.main) == 1 && length(data.scaleway_mnq_sqs.existing) == 0
    error_message = "Queues must be activated by the module on an empty project"
  }
  assert {
    condition     = scaleway_mnq_sqs_queue.jobs["production-transcode"].name == "ochocast-production-transcode" && scaleway_mnq_sqs_queue.jobs["staging-merge"].name == "ochocast-staging-merge" && scaleway_mnq_sqs_queue.jobs["staging-render"].name == "ochocast-staging-render"
    error_message = "queue names must match the examples (ochocast-<environment>-<transcode|merge|render>)"
  }
  assert {
    condition     = alltrue([for q in scaleway_mnq_sqs_queue.jobs : q.visibility_timeout_seconds >= 3900 && one(q.dead_letter_queue).max_receive_count == 5])
    error_message = "every queue needs a visibility timeout of 3900 s or more and a dead-letter queue after 5 receives"
  }
  assert {
    condition     = alltrue([for k, q in scaleway_mnq_sqs_queue.dead_letter : q.name == "ochocast-${k}-dead"])
    error_message = "dead-letter queues are named <queue>-dead"
  }
}

run "backend_only_sends_relays_only_receive" {
  command = plan
  assert {
    condition = alltrue([for c in scaleway_mnq_sqs_credentials.backend :
    one(c.permissions).can_publish && !one(c.permissions).can_receive && !one(c.permissions).can_manage])
    error_message = "the backend key must only publish"
  }
  assert {
    condition = alltrue([for c in scaleway_mnq_sqs_credentials.relay :
    one(c.permissions).can_receive && !one(c.permissions).can_publish && !one(c.permissions).can_manage])
    error_message = "the relay key must only receive"
  }
  assert {
    condition     = one(scaleway_mnq_sqs_credentials.manager.permissions).can_manage && !one(scaleway_mnq_sqs_credentials.manager.permissions).can_receive
    error_message = "only Terraform's own key may manage queues"
  }
}

run "reuses_an_activated_project" {
  command = plan
  variables {
    sqs_already_activated = true
  }
  assert {
    condition     = length(scaleway_mnq_sqs.main) == 0 && length(data.scaleway_mnq_sqs.existing) == 1
    error_message = "an activated project must be read, not managed"
  }
  assert {
    condition     = output.chart_values["staging"].endpoint == "https://sqs.mnq.fr-par.scaleway.com"
    error_message = "the endpoint comes from the activated project"
  }
}

run "one_environment" {
  command = plan
  variables {
    environments = ["production"]
  }
  assert {
    condition     = keys(output.chart_values) == ["production"] && output.chart_values["production"].region == "fr-par"
    error_message = "outputs are keyed by environment"
  }
}

run "refuses_environment_with_dash" {
  command = plan
  variables {
    environments = ["pre-prod"]
  }
  expect_failures = [var.environments]
}

run "refuses_queue_name_over_80_characters" {
  command = plan
  variables {
    name = "a-very-long-company-name-for-the-ochocast-video-platform-queues-x"
  }
  expect_failures = [scaleway_mnq_sqs_queue.jobs]
}
