# tofu test (no credentials: the providers are mocked)
mock_provider "scaleway" {
  # The provider checks ID formats, so the mocks need realistic ones.
  mock_resource "scaleway_instance_ip" {
    defaults = { id = "fr-par-1/33333333-3333-3333-3333-333333333333", address = "203.0.113.20" }
  }
  mock_resource "scaleway_instance_security_group" {
    defaults = { id = "fr-par-1/44444444-4444-4444-4444-444444444444" }
  }
  mock_resource "scaleway_vpc_private_network" {
    defaults = { id = "fr-par/55555555-5555-5555-5555-555555555555" }
  }
  mock_resource "scaleway_block_volume" {
    defaults = { id = "fr-par-1/66666666-6666-6666-6666-666666666666" }
  }
}
mock_provider "talos" {}

variables {
  project_id     = "00000000-0000-0000-0000-000000000000"
  admin_cidrs    = ["203.0.113.10/32"]
  talos_image_id = "00000000-0000-0000-0000-000000000000"
}

run "workers_fit_the_media_workers" {
  command = plan
  assert {
    condition     = alltrue([for s in scaleway_instance_server.worker : s.type == "DEV1-XL"])
    error_message = "the default workers must fit the transcoding, merge and subtitle workers of both environments"
  }
  assert {
    condition     = alltrue([for v in scaleway_block_volume.worker_ephemeral : v.size_in_gb >= 100]) && alltrue([for v in scaleway_block_volume.controlplane_ephemeral : v.size_in_gb >= 40])
    error_message = "the merge scratch disk (40 GiB) and recording uploads (20 GiB) need room on the nodes"
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.worker.config_patches), "ochocast.io/media")
    error_message = "worker nodes must carry the label the media workers select"
  }
  assert {
    # The second control plane patch holds the node addresses, unknown at plan: the label would be in the first.
    condition     = !strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "ochocast.io/media")
    error_message = "control plane nodes must not run the media workers"
  }
  assert {
    condition     = length(scaleway_domain_record.ingress) == 0
    error_message = "no DNS record without dns_zone"
  }
}

run "dns_records_on_every_node" {
  command = plan
  variables {
    dns_zone  = "example.org"
    dns_names = ["live", "sfu"]
  }
  assert {
    condition     = length(scaleway_domain_record.ingress) == 10
    error_message = "each name needs one A record per node (3 control planes and 2 workers)"
  }
}
