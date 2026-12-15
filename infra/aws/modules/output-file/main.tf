locals {
  values_dir = var.base_location
}

# Drops the old secrets files from state without deleting them.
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

# The instance's cloud-values.yaml is a user file, not a managed resource: OpenTofu only sets the keys below in it,
# and destroy leaves it alone. It is copied from deploy/template when missing.
removed {
  from = local_sensitive_file.global_cloud_values
  lifecycle {
    destroy = false
  }
}

locals {
  cloud_values_file = "${local.values_dir}/cloud-values.yaml"

  cloud_values = {
    "global.s3.region"                    = var.cloud_storage_region
    "global.s3.bucket"                    = var.storage_bucket_public
    "global.database.host"                = var.postgres_host != "" ? var.postgres_host : "common-services-postgresql.common-services.svc.cluster.local"
    "global.cloud.iam.appRoleArn"         = var.app_sa_role_arn
    "global.cloud.postgres.host"          = var.postgres_host != "" ? var.postgres_host : null
    "global.cloud.signals.publicHost"     = var.signals_public_hosts[0]
    "global.cloud.signals.hostBindings"   = var.signals_host_bindings
    "global.cloud.signals.allowedOrigins" = var.signals_allowed_origins
    "global.cloud.signals.network"        = var.signals_network
  }
}

resource "terraform_data" "cloud_values" {
  triggers_replace = [sha256(jsonencode(local.cloud_values)), fileexists(local.cloud_values_file)]

  provisioner "local-exec" {
    command     = "python3 ${path.module}/set-yaml-values.py \"$FILE\""
    environment = { FILE = local.cloud_values_file, VALUES = jsonencode(local.cloud_values) }
  }
}
