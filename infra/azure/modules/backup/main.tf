locals {
  environment_name = "${var.building_block}-${var.environment}"
  name             = "${local.environment_name}-backup"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)

  # Backup data lands in its own storage account; global names, 3-24 lowercase letters/digits.
  account_name = "${substr(lower(replace(local.environment_name, "/[^a-zA-Z0-9]/", "")), 0, 16)}bk${substr(sha1("${data.azurerm_client_config.current.subscription_id}/${var.resource_group_name}"), 0, 6)}"
}

data "azurerm_client_config" "current" {}

resource "terraform_data" "inputs_check" {
  lifecycle {
    precondition {
      condition     = can(regex("^R/.+/P", var.backup_schedule)) && var.backup_retention_days >= 1 && var.backup_retention_days <= 360
      error_message = "backup.enabled is true: set backup.schedule (ISO 8601, e.g. R/2025-01-01T18:30:00+00:00/P1D) and backup.retention_days (1-360) in infra.yaml."
    }
  }
}

resource "azurerm_data_protection_backup_vault" "this" {
  name                       = "${local.name}-vault"
  location                   = var.location
  resource_group_name        = var.resource_group_name
  datastore_type             = "VaultStore"
  redundancy                 = "LocallyRedundant"
  immutability               = var.backup_vault_lock ? "Unlocked" : "Disabled"
  soft_delete                = var.backup_force_destroy ? "Off" : "On"
  retention_duration_in_days = var.backup_force_destroy ? null : 14
  tags                       = local.common_tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_resource_group" "snapshots" {
  name     = "${var.resource_group_name}-backup-snapshots"
  location = var.location
  tags     = local.common_tags
}

#trivy:ignore:AZU-0012 private container, TLS 1.2; network rules would also lock out the deployer. Shared keys stay on.
#trivy:ignore:AZU-0058 single-region backups for now
#trivy:ignore:AZU-0060 Microsoft-managed keys encrypt at rest
#trivy:ignore:AZU-0061 Azure already encrypts at rest; double encryption is fixed at creation
#trivy:ignore:AZU-0057 classic Storage Analytics logs are not used
resource "azurerm_storage_account" "backup" {
  name                            = local.account_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  tags                            = local.common_tags
}

resource "azurerm_storage_container" "backup" {
  name                  = "aks-backup"
  storage_account_id    = azurerm_storage_account.backup.id
  container_access_type = "private"
}

# The backup agent the AKS service installs; it writes cluster state to the container above.
resource "azurerm_kubernetes_cluster_extension" "backup" {
  name              = "azure-aks-backup"
  cluster_id        = var.cluster_id
  extension_type    = "microsoft.dataprotection.kubernetes"
  release_train     = "stable"
  release_namespace = "dataprotection-microsoft"

  configuration_settings = {
    "configuration.backupStorageLocation.bucket"                = azurerm_storage_container.backup.name
    "configuration.backupStorageLocation.config.resourceGroup"  = var.resource_group_name
    "configuration.backupStorageLocation.config.storageAccount" = azurerm_storage_account.backup.name
    "configuration.backupStorageLocation.config.subscriptionId" = data.azurerm_client_config.current.subscription_id
    "credentials.tenantId"                                      = data.azurerm_client_config.current.tenant_id
  }
}

resource "azurerm_role_assignment" "extension_storage" {
  scope                = azurerm_storage_account.backup.id
  role_definition_name = "Storage Account Contributor"
  principal_id         = azurerm_kubernetes_cluster_extension.backup.aks_assigned_identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# The extension writes blobs with Entra ID auth, which needs a data role; the role above covers the account only.
resource "azurerm_role_assignment" "extension_blob_data" {
  scope                = azurerm_storage_account.backup.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_kubernetes_cluster_extension.backup.aks_assigned_identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_kubernetes_cluster_trusted_access_role_binding" "backup" {
  name                  = "backup-vault"
  kubernetes_cluster_id = var.cluster_id
  roles                 = ["Microsoft.DataProtection/backupVaults/backup-operator"]
  source_resource_id    = azurerm_data_protection_backup_vault.this.id
}

resource "azurerm_role_assignment" "vault_cluster_reader" {
  scope                = var.cluster_id
  role_definition_name = "Reader"
  principal_id         = azurerm_data_protection_backup_vault.this.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "vault_snapshots_reader" {
  scope                = azurerm_resource_group.snapshots.id
  role_definition_name = "Reader"
  principal_id         = azurerm_data_protection_backup_vault.this.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "vault_snapshots_contributor" {
  scope                = azurerm_resource_group.snapshots.id
  role_definition_name = "Disk Snapshot Contributor"
  principal_id         = azurerm_data_protection_backup_vault.this.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "vault_storage_reader" {
  scope                = azurerm_storage_account.backup.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_data_protection_backup_vault.this.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "cluster_snapshots_contributor" {
  scope                = azurerm_resource_group.snapshots.id
  role_definition_name = "Contributor"
  principal_id         = var.cluster_identity_principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_data_protection_backup_policy_kubernetes_cluster" "this" {
  name                            = "${local.name}-policy"
  resource_group_name             = var.resource_group_name
  vault_name                      = azurerm_data_protection_backup_vault.this.name
  backup_repeating_time_intervals = [var.backup_schedule]

  default_retention_rule {
    life_cycle {
      data_store_type = "OperationalStore"
      duration        = "P${var.backup_retention_days}D"
    }
  }

  depends_on = [terraform_data.inputs_check]
}

resource "time_sleep" "rbac" { # let the role assignments apply before the vault validates them
  create_duration = "90s"
  depends_on = [
    azurerm_role_assignment.extension_storage,
    azurerm_role_assignment.extension_blob_data,
    azurerm_kubernetes_cluster_trusted_access_role_binding.backup,
    azurerm_role_assignment.vault_cluster_reader,
    azurerm_role_assignment.vault_snapshots_reader,
    azurerm_role_assignment.vault_snapshots_contributor,
    azurerm_role_assignment.vault_storage_reader,
    azurerm_role_assignment.cluster_snapshots_contributor,
  ]
}

resource "azurerm_data_protection_backup_instance_kubernetes_cluster" "this" {
  name                         = "${local.name}-cluster"
  location                     = var.location
  vault_id                     = azurerm_data_protection_backup_vault.this.id
  kubernetes_cluster_id        = var.cluster_id
  snapshot_resource_group_name = azurerm_resource_group.snapshots.name
  backup_policy_id             = azurerm_data_protection_backup_policy_kubernetes_cluster.this.id

  backup_datasource_parameters {
    excluded_namespaces              = var.excluded_namespaces
    cluster_scoped_resources_enabled = true
    volume_snapshot_enabled          = true
  }

  depends_on = [azurerm_kubernetes_cluster_extension.backup, time_sleep.rbac]
}
