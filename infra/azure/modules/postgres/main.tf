locals {
  environment_name = "${var.building_block}-${var.environment}"
  name             = "${local.environment_name}-postgres"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)

  storage_sizes_mb = [32768, 65536, 131072, 262144, 524288, 1048576, 2097152, 4193280, 8388608, 16777216, 33553408]
  storage_mb       = try([for s in local.storage_sizes_mb : s if s >= var.storage_gb * 1024][0], max(local.storage_sizes_mb...))
}

resource "azurerm_private_dns_zone" "postgres" {
  name                = "${local.name}.private.postgres.database.azure.com"
  resource_group_name = var.resource_group_name
  tags                = local.common_tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  name                 = "${local.name}-vnet"
  private_dns_zone_id  = azurerm_private_dns_zone.postgres.id
  virtual_network_id   = var.vnet_id
  registration_enabled = false
  tags                 = local.common_tags
}

# Keeps the first admin login. Azure replaces the server when it changes, and the delete lock does not stop a replacement.
resource "terraform_data" "admin_username" {
  input = var.admin_username

  lifecycle {
    ignore_changes = [input]
  }
}

resource "azurerm_postgresql_flexible_server" "this" {
  name                          = local.name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  version                       = var.engine_version
  sku_name                      = var.sku_name
  storage_mb                    = local.storage_mb
  auto_grow_enabled             = var.auto_grow
  zone                          = var.zone
  delegated_subnet_id           = var.delegated_subnet_id
  private_dns_zone_id           = azurerm_private_dns_zone.postgres.id
  public_network_access_enabled = false
  administrator_login           = var.admin_username
  administrator_password        = var.admin_password
  backup_retention_days         = var.backup_retention_days
  geo_redundant_backup_enabled  = false
  tags                          = local.common_tags

  dynamic "high_availability" {
    for_each = var.multi_az ? [1] : []
    content {
      mode = "ZoneRedundant"
    }
  }

  lifecycle {
    # Azure swaps the zones on failover. Auto-grow raises storage_mb, and a lower configured value would replace the server.
    ignore_changes = [zone, high_availability[0].standby_availability_zone, storage_mb]

    precondition {
      condition     = terraform_data.admin_username.output == var.admin_username
      error_message = "database.admin_username cannot change after the Postgres server is created: Azure would delete and recreate the server. Set it back in infra.yaml. If no server exists yet, run terragrunt apply -replace=terraform_data.admin_username in the postgres unit."
    }

    precondition {
      condition     = nonsensitive(var.admin_password != "")
      error_message = "global.secrets.postgres.adminPassword in secrets.yaml is empty. Run deploy/generate_secrets.sh to get one."
    }
  }

  depends_on = [azurerm_private_dns_zone_virtual_network_link.postgres]
}

resource "azurerm_postgresql_flexible_server_configuration" "extensions" {
  name      = "azure.extensions"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = join(",", var.extensions)
}

#trivy:ignore:AZU-0020 private server inside the VNet only; database.force_ssl turns TLS on
resource "azurerm_postgresql_flexible_server_configuration" "secure_transport" {
  name      = "require_secure_transport"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = var.force_ssl ? "on" : "off"

  depends_on = [azurerm_postgresql_flexible_server_configuration.extensions] # server parameters must change one at a time
}

resource "azurerm_postgresql_flexible_server_configuration" "min_tls" {
  name      = "ssl_min_protocol_version"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = "TLSv1.2"

  depends_on = [azurerm_postgresql_flexible_server_configuration.secure_transport]
}

resource "azurerm_postgresql_flexible_server_configuration" "log_checkpoints" {
  name      = "log_checkpoints"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = "on"

  depends_on = [azurerm_postgresql_flexible_server_configuration.min_tls]
}

resource "azurerm_postgresql_flexible_server_configuration" "log_connections" {
  name      = "log_connections"
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = "on"

  depends_on = [azurerm_postgresql_flexible_server_configuration.log_checkpoints]
}

resource "azurerm_postgresql_flexible_server_configuration" "connection_throttle" {
  name      = "connection_throttle.enable" # off by default on Azure
  server_id = azurerm_postgresql_flexible_server.this.id
  value     = "on"

  depends_on = [azurerm_postgresql_flexible_server_configuration.log_connections]
}

resource "azurerm_management_lock" "postgres" {
  count      = var.deletion_protection ? 1 : 0
  name       = "${local.name}-no-delete"
  scope      = azurerm_postgresql_flexible_server.this.id
  lock_level = "CanNotDelete"
  notes      = "infra.yaml database.deletion_protection; set it false before destroying"
}
