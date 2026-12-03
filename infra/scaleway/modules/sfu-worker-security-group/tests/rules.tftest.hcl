# tofu test (no credentials: the provider is mocked)
mock_provider "scaleway" {}

run "one_signaling_rule_per_node" {
  command = plan
  variables {
    controlplane_source_cidrs = ["203.0.113.10/32", "203.0.113.11/32"]
  }
  assert {
    condition     = length([for r in scaleway_instance_security_group.sfu_worker.inbound_rule : r if r.port == 8090]) == 2
    error_message = "every node address needs its own signaling rule"
  }
  assert {
    condition     = length([for r in scaleway_instance_security_group.sfu_worker.inbound_rule : r if r.port == 8083 && r.ip_range != "0.0.0.0/0"]) == 2
    error_message = "the recorder on a worker must be reachable from every node address, and only from them"
  }
}

run "refuses_world_open_signaling" {
  command = plan
  variables {
    controlplane_source_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.controlplane_source_cidrs]
}

run "refuses_empty_list" {
  command = plan
  variables {
    controlplane_source_cidrs = []
  }
  expect_failures = [var.controlplane_source_cidrs]
}
