locals {
  environment_name = "${var.building_block}-${var.environment}"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)
}

data "azurerm_client_config" "current" {}

# The IRSA app_sa role's equivalent: one identity, trusted by the listed service accounts only.
resource "azurerm_user_assigned_identity" "app_sa" {
  name                = "${local.environment_name}-app-sa"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags
}

resource "azurerm_federated_identity_credential" "app_sa" {
  for_each                  = toset(var.service_account_subjects)
  name                      = replace(trimprefix(each.value, "system:serviceaccount:"), ":", "-")
  user_assigned_identity_id = azurerm_user_assigned_identity.app_sa.id
  issuer                    = var.oidc_issuer_url
  subject                   = each.value
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_role_assignment" "app_blob" {
  scope                = var.app_container_scope
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.app_sa.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "app_blob_delegator" {
  scope                = var.storage_account_id
  role_definition_name = "Storage Blob Delegator" # user delegation SAS = the S3 presigned URL
  principal_id         = azurerm_user_assigned_identity.app_sa.principal_id
  principal_type       = "ServicePrincipal"
}
