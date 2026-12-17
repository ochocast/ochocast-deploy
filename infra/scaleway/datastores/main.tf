# Managed PostgreSQL on the cluster's private network (no public endpoint), one database and
# one non-admin user per environment for the application and another for its Keycloak, and the
# four buckets per environment with an access key.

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
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "scaleway" {
  region     = var.region
  project_id = var.project_id
}

locals {
  purposes = ["media", "miniature", "profile-picture", "branding"]
  buckets = {
    for pair in setproduct(var.environments, local.purposes) :
    "${pair[0]}-${pair[1]}" => { environment = pair[0], purpose = pair[1] }
  }
}

resource "random_password" "admin" {
  length      = 32
  special     = true
  min_special = 1
  min_upper   = 1
  min_lower   = 1
  min_numeric = 1
}

resource "scaleway_rdb_instance" "main" {
  name              = "${var.name}-db"
  engine            = "PostgreSQL-15"
  node_type         = var.db_node_type
  is_ha_cluster     = var.db_high_availability
  volume_type       = "sbs_5k"
  volume_size_in_gb = var.db_volume_gb

  user_name = "ochocast_admin"
  password  = random_password.admin.result

  disable_backup            = false
  backup_schedule_frequency = 24
  backup_schedule_retention = var.db_backup_retention_days

  # Private endpoint only: reachable from the cluster nodes, not from the Internet.
  private_network {
    pn_id       = var.private_network_id
    enable_ipam = true
  }

  tags = [var.name, "ochocast"]
}

# Scaleway requires a digit, an upper, a lower and a special character; "-" and "_" need no escaping in a DSN.
resource "random_password" "env" {
  for_each         = toset(var.environments)
  length           = 32
  special          = true
  override_special = "-_"
  min_special      = 1
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
}

resource "scaleway_rdb_database" "env" {
  for_each    = toset(var.environments)
  instance_id = scaleway_rdb_instance.main.id
  name        = "ochocast_${each.key}"
}

resource "scaleway_rdb_user" "env" {
  for_each    = toset(var.environments)
  instance_id = scaleway_rdb_instance.main.id
  name        = "ochocast_${each.key}"
  password    = random_password.env[each.key].result
  is_admin    = false
}

resource "scaleway_rdb_privilege" "env" {
  for_each      = toset(var.environments)
  instance_id   = scaleway_rdb_instance.main.id
  user_name     = scaleway_rdb_user.env[each.key].name
  database_name = scaleway_rdb_database.env[each.key].name
  permission    = "all"
}

# Keycloak gets its own database and user per environment: a compromised Keycloak cannot read
# application data, and each can be restored on its own.
resource "random_password" "keycloak" {
  for_each         = toset(var.environments)
  length           = 32
  special          = true
  override_special = "-_"
  min_special      = 1
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
}

resource "scaleway_rdb_database" "keycloak" {
  for_each    = toset(var.environments)
  instance_id = scaleway_rdb_instance.main.id
  name        = "keycloak_${each.key}"
}

resource "scaleway_rdb_user" "keycloak" {
  for_each    = toset(var.environments)
  instance_id = scaleway_rdb_instance.main.id
  name        = "keycloak_${each.key}"
  password    = random_password.keycloak[each.key].result
  is_admin    = false
}

resource "scaleway_rdb_privilege" "keycloak" {
  for_each      = toset(var.environments)
  instance_id   = scaleway_rdb_instance.main.id
  user_name     = scaleway_rdb_user.keycloak[each.key].name
  database_name = scaleway_rdb_database.keycloak[each.key].name
  permission    = "all"
}

resource "scaleway_object_bucket" "env" {
  for_each = local.buckets
  name     = "${var.bucket_prefix}-${each.key}"
  # false: a destroy fails on a bucket that still holds files. See "Tear down" in ../README.md.
  force_destroy = var.force_destroy

  cors_rule {
    allowed_origins = [var.public_urls[each.value.environment]]
    allowed_methods = ["GET", "HEAD", "PUT", "POST", "DELETE"]
    allowed_headers = ["*"]
    expose_headers  = ["ETag", "Accept-Ranges", "Content-Length", "Content-Range"]
    max_age_seconds = 3000
  }

  tags = {
    environment = each.value.environment
    purpose     = each.value.purpose
  }

  lifecycle {
    precondition {
      condition     = length("${var.bucket_prefix}-${each.key}") <= 63
      error_message = "Bucket name ${var.bucket_prefix}-${each.key} is longer than 63 characters: shorten bucket_prefix."
    }
    precondition {
      condition     = contains(keys(var.public_urls), each.value.environment)
      error_message = "public_urls has no entry for environment ${each.value.environment}."
    }
  }
}

# One key per environment. Scaleway IAM scopes Object Storage per project, not per bucket:
# for strict isolation between environments, use one Scaleway project per environment.
resource "scaleway_iam_application" "storage" {
  for_each    = toset(var.environments)
  name        = "${var.name}-${each.key}-storage"
  description = "Ochocast ${each.key} object storage"
}

resource "scaleway_iam_policy" "storage" {
  for_each       = toset(var.environments)
  name           = "${var.name}-${each.key}-storage"
  application_id = scaleway_iam_application.storage[each.key].id
  rule {
    project_ids          = [var.project_id]
    permission_set_names = ["ObjectStorageObjectsRead", "ObjectStorageObjectsWrite", "ObjectStorageObjectsDelete", "ObjectStorageBucketsRead"]
  }
}

resource "scaleway_iam_api_key" "storage" {
  for_each           = toset(var.environments)
  application_id     = scaleway_iam_application.storage[each.key].id
  default_project_id = var.project_id
  description        = "Ochocast ${each.key} object storage"

  # Scaleway sets expires_at server-side; without this every plan replaces the key (= rotates the S3 credentials).
  lifecycle {
    ignore_changes = [expires_at]
  }
}
