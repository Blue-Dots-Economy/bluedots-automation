locals {
  environment_name = "${var.building_block}-${var.environment}"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)

  # Storage account names are global, 3-24 lowercase letters/digits: a short prefix plus a stable hash.
  account_name = "${substr(lower(replace(local.environment_name, "/[^a-zA-Z0-9]/", "")), 0, 18)}${substr(sha1("${data.azurerm_client_config.current.subscription_id}/${var.resource_group_name}"), 0, 6)}"

  any_public     = anytrue([for v in values(var.buckets) : v.type == "public"])
  any_versioning = anytrue([for v in values(var.buckets) : v.versioning_enabled])
  any_cors       = anytrue([for v in values(var.buckets) : v.cors_enabled]) && length(var.cors_allowed_origins) > 0
}

data "azurerm_client_config" "current" {}

#trivy:ignore:AZU-0012 shared keys off, Entra ID only; network rules would also lock out the deployer
#trivy:ignore:AZU-0058 zone-redundant by default; azure.storage_replication can pick GRS/GZRS
#trivy:ignore:AZU-0061 Azure already encrypts at rest; double encryption is fixed at creation
#trivy:ignore:AZU-0057 classic Storage Analytics logs are not used; access is Entra ID only
resource "azurerm_storage_account" "this" {
  name                            = local.account_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.replication_type
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = local.any_public
  shared_access_key_enabled       = false # Entra ID only: apps use workload identity, signed links use user delegation SAS
  default_to_oauth_authentication = true
  tags                            = local.common_tags

  blob_properties {
    versioning_enabled = local.any_versioning

    dynamic "cors_rule" {
      for_each = local.any_cors ? [1] : []
      content {
        allowed_headers    = ["*"]
        allowed_methods    = var.cors_allowed_methods
        allowed_origins    = var.cors_allowed_origins
        exposed_headers    = ["ETag"]
        max_age_in_seconds = var.cors_max_age_seconds
      }
    }
  }
}

resource "azurerm_storage_container" "this" {
  for_each              = var.buckets
  name                  = each.key
  storage_account_id    = azurerm_storage_account.this.id
  container_access_type = each.value.type == "public" ? "blob" : "private"
}

# One policy per account, so every rule lives here; prefixes are "<container>/<prefix>" and must stay non-empty.
resource "azurerm_storage_management_policy" "this" {
  count              = var.campaign_export_expiry_days > 0 || var.bulk_upload_retention_days > 0 ? 1 : 0
  storage_account_id = azurerm_storage_account.this.id

  dynamic "rule" {
    for_each = var.campaign_export_expiry_days > 0 ? [1] : []
    content {
      name    = "campaign-export-expiry"
      enabled = true
      filters {
        blob_types   = ["blockBlob"]
        prefix_match = [for k in keys(var.buckets) : "${k}/${var.campaign_export_prefix}"]
      }
      actions {
        base_blob {
          delete_after_days_since_creation_greater_than = var.campaign_export_expiry_days
        }
        version {
          delete_after_days_since_creation = 1 # a retried export overwrites its key; drop the old copy too
        }
      }
    }
  }

  dynamic "rule" {
    for_each = var.bulk_upload_retention_days > 0 ? [1] : []
    content {
      name    = "bulk-upload-expiry"
      enabled = true
      filters {
        blob_types   = ["blockBlob"]
        prefix_match = [for k in keys(var.buckets) : "${k}/${var.bulk_upload_prefix}"]
      }
      actions {
        base_blob {
          delete_after_days_since_creation_greater_than = var.bulk_upload_retention_days
        }
        version {
          delete_after_days_since_creation = 1
        }
      }
    }
  }
}
