output "db_host" {
  description = "Private address of the database, for postgresql.external.host."
  value       = scaleway_rdb_instance.main.private_network[0].ip
}

output "db_port" {
  value = scaleway_rdb_instance.main.private_network[0].port
}

output "databases" {
  description = "Database and user name per environment."
  value       = { for e in var.environments : e => { database = scaleway_rdb_database.env[e].name, username = scaleway_rdb_user.env[e].name } }
}

output "db_passwords" {
  description = "Put each into the environment's database Secret (key: password)."
  value       = { for e in var.environments : e => random_password.env[e].result }
  sensitive   = true
}

output "keycloak_databases" {
  description = "Keycloak database and user per environment, for oidc.bundled.database."
  value       = { for e in var.environments : e => { database = scaleway_rdb_database.keycloak[e].name, username = scaleway_rdb_user.keycloak[e].name } }
}

output "keycloak_db_passwords" {
  description = "Put each into the environment's Keycloak database Secret (key: password)."
  value       = { for e in var.environments : e => random_password.keycloak[e].result }
  sensitive   = true
}

output "buckets" {
  description = "Bucket names per environment, for objectStorage.buckets."
  value = {
    for e in var.environments : e => {
      media          = scaleway_object_bucket.env["${e}-media"].name
      miniature      = scaleway_object_bucket.env["${e}-miniature"].name
      profilePicture = scaleway_object_bucket.env["${e}-profile-picture"].name
      branding       = scaleway_object_bucket.env["${e}-branding"].name
    }
  }
}

output "storage_endpoint" {
  value = "https://s3.${var.region}.scw.cloud"
}

output "storage_keys" {
  description = "Per environment: accessKey and secretKey for the storage Secret."
  value       = { for e in var.environments : e => { accessKey = scaleway_iam_api_key.storage[e].access_key, secretKey = scaleway_iam_api_key.storage[e].secret_key } }
  sensitive   = true
}
