# Reusable child module — provider-free: declares the provider
# requirement but configures no provider. The calling root module owns the
# provider/backend configuration.
terraform {
  required_version = ">= 1.0"

  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = "~> 2.30"
    }
  }
}
