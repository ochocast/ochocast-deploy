# tofu test (no credentials: the providers are mocked)
mock_provider "scaleway" {
  # The provider checks ID formats, so the mocks need realistic ones.
  mock_resource "scaleway_rdb_instance" {
    defaults = { id = "fr-par/11111111-1111-1111-1111-111111111111" }
  }
  mock_resource "scaleway_iam_application" {
    defaults = { id = "22222222-2222-2222-2222-222222222222" }
  }
}
mock_provider "random" {}

variables {
  project_id         = "00000000-0000-0000-0000-000000000000"
  private_network_id = "fr-par/00000000-0000-0000-0000-000000000000"
  bucket_prefix      = "example-ochocast"
  public_urls        = { staging = "https://staging.example.org", production = "https://live.example.org" }
}

run "example_is_accepted" {
  command = plan
  assert {
    condition     = length(scaleway_object_bucket.env) == 8
    error_message = "two environments need eight buckets"
  }
}

run "refuses_environment_with_dash" {
  command = plan
  variables {
    environments = ["pre-prod"]
    public_urls  = { "pre-prod" = "https://preprod.example.org" }
  }
  expect_failures = [var.environments]
}

run "refuses_bucket_name_over_63_characters" {
  command = plan
  variables {
    bucket_prefix = "a-very-long-company-name-for-ochocast-buckets-x"
  }
  expect_failures = [scaleway_object_bucket.env]
}

run "refuses_environment_without_public_url" {
  command = plan
  variables {
    environments = ["staging", "production", "demo"]
  }
  expect_failures = [scaleway_object_bucket.env]
}
