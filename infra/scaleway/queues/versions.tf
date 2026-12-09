terraform {
  required_version = ">= 1.6"
  # State in a Scaleway bucket: tofu init -backend-config=../backend.hcl -backend-config="key=<module>.tfstate"
  # (see ../backend.hcl.example).
  backend "s3" {}

  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = "~> 2.30"
    }
  }
}

# Credentials: SCW_ACCESS_KEY / SCW_SECRET_KEY in the environment, or ~/.config/scw/config.yaml.
provider "scaleway" {
  region     = var.region
  project_id = var.project_id
}
