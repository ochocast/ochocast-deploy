# tofu test (no credentials: the providers are mocked)
mock_provider "scaleway" {
  # The provider checks ID formats, so the mocks need realistic ones.
  mock_resource "scaleway_iam_application" {
    defaults = { id = "22222222-2222-2222-2222-222222222222" }
  }
  mock_resource "scaleway_instance_ip" {
    defaults = { id = "fr-par-1/33333333-3333-3333-3333-333333333333", address = "203.0.113.20" }
  }
  mock_resource "scaleway_instance_security_group" {
    defaults = { id = "fr-par-1/44444444-4444-4444-4444-444444444444" }
  }
}
mock_provider "random" {}

variables {
  project_id                = "11111111-1111-1111-1111-111111111111"
  controlplane_source_cidrs = ["203.0.113.10/32"]
}

run "key_only_manages_instances_of_the_sfu_project" {
  command = plan
  assert {
    condition     = one(scaleway_iam_policy.controlplane.rule).permission_set_names == toset(["InstancesFullAccess"])
    error_message = "the control plane key must only get InstancesFullAccess"
  }
  assert {
    condition     = one(scaleway_iam_policy.controlplane.rule).project_ids == tolist([var.project_id])
    error_message = "the control plane key must be limited to the SFU project"
  }
}
