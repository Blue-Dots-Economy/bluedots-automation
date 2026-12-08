locals {
  values_dir = "${var.base_location}/.."
}

# Secrets now live in the instance's secrets.yaml; forget the old generated file without deleting it.
removed {
  from = local_sensitive_file.global_secrets
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_sensitive_file.global_credentials
  lifecycle {
    destroy = false
  }
}

# OpenTofu-generated non-secret values — cloud infra outputs (S3, IRSA) plus
# values computed from user inputs that plain YAML anchors can't express
# (list indexing, string join, path concatenation).
resource "local_sensitive_file" "global_cloud_values" {
  filename        = "${local.values_dir}/cloud-values.yaml"
  file_permission = "0600"
  content = templatefile("${path.module}/cloud-values.yaml.tfpl", {
    cloud_storage_region     = var.cloud_storage_region
    storage_bucket_public    = var.storage_bucket_public
    app_sa_role_arn          = var.app_sa_role_arn
    signals_public_hosts     = var.signals_public_hosts
    signals_allowed_origins  = var.signals_allowed_origins
    signals_network          = var.signals_network
    signals_host_bindings    = var.signals_host_bindings
    postgres_host            = var.postgres_host
    campaign_manager_db_host = var.postgres_host != "" ? var.postgres_host : "common-services-postgresql.common-services.svc.cluster.local"
  })
}
