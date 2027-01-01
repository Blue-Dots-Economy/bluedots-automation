locals {
  environment_name = "${var.building_block}-${var.environment}"
  cluster_name     = "${local.environment_name}-cluster"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)

  # Key Vault names are global, 3-24 chars: a short prefix plus a stable hash of the resource group.
  key_vault_name = "${substr(replace(local.environment_name, "/[^a-zA-Z0-9]/", ""), 0, 15)}kv${substr(sha1("${data.azurerm_client_config.current.subscription_id}/${var.resource_group_name}"), 0, 6)}"
}

data "azurerm_client_config" "current" {}

# ── Control-plane identity: joins the BYO subnet and reads the Secrets-encryption key ──

resource "azurerm_user_assigned_identity" "cluster" {
  name                = "${local.cluster_name}-identity"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags
}

resource "azurerm_role_assignment" "cluster_network" {
  scope                = var.vnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.cluster.principal_id
  principal_type       = "ServicePrincipal"
}

# ── Kubernetes Secrets encrypted at rest with a customer-managed key (KMS v2) ──

#trivy:ignore:AZU-0013 RBAC-only vault; network rules would lock out the deployer and the AKS KMS public mode
resource "azurerm_key_vault" "secrets" {
  name                       = local.key_vault_name
  location                   = var.location
  resource_group_name        = var.resource_group_name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = true # required by AKS KMS
  soft_delete_retention_days = 7
  tags                       = local.common_tags
}

resource "azurerm_role_assignment" "admin_group_key_officer" { # every operator in an admin group can plan/apply
  for_each             = toset(var.admin_group_object_ids)
  scope                = azurerm_key_vault.secrets.id
  role_definition_name = "Key Vault Crypto Officer"
  principal_id         = each.value
  principal_type       = "Group"
}

resource "azurerm_role_assignment" "deployer_key_officer" { # no admin groups: only the first deployer
  count                = length(var.admin_group_object_ids) == 0 ? 1 : 0
  scope                = azurerm_key_vault.secrets.id
  role_definition_name = "Key Vault Crypto Officer"
  principal_id         = data.azurerm_client_config.current.object_id

  lifecycle {
    ignore_changes = [principal_id] # another operator's apply must not take it over
  }
}

resource "azurerm_role_assignment" "cluster_key_user" {
  scope                = azurerm_key_vault.secrets.id
  role_definition_name = "Key Vault Crypto User"
  principal_id         = azurerm_user_assigned_identity.cluster.principal_id
  principal_type       = "ServicePrincipal"
}

resource "time_sleep" "rbac" { # role assignments take a minute to reach Key Vault and ARM
  create_duration = "90s"
  depends_on = [
    azurerm_role_assignment.admin_group_key_officer,
    azurerm_role_assignment.deployer_key_officer,
    azurerm_role_assignment.cluster_key_user,
    azurerm_role_assignment.cluster_network,
  ]
}

#trivy:ignore:AZU-0014 rotated yearly by the rotation policy; an expiry would break KMS on the pinned version
resource "azurerm_key_vault_key" "secrets" {
  name         = "${local.cluster_name}-secrets"
  key_vault_id = azurerm_key_vault.secrets.id
  key_type     = "RSA"
  key_size     = 2048
  key_opts     = ["encrypt", "decrypt", "wrapKey", "unwrapKey"]

  rotation_policy { # no expiry: KMS stays on its pinned version until the next apply
    automatic {
      time_after_creation = "P1Y"
    }
  }

  depends_on = [time_sleep.rbac]
}

# ── Optional control-plane logs (the CloudWatch equivalent) ──

resource "azurerm_log_analytics_workspace" "this" {
  count               = var.monitoring_enabled ? 1 : 0
  name                = "${local.cluster_name}-logs"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku                 = "PerGB2018"
  retention_in_days   = var.monitoring_retention_days
  tags                = local.common_tags
}

# Keeps the first value of cluster.public_endpoint. Azure replaces the cluster when it changes, so the cluster's precondition compares against this.
resource "terraform_data" "endpoint_mode" {
  input = var.public_endpoint

  lifecycle {
    ignore_changes = [input]
  }
}

#trivy:ignore:AZU-0067 Azure encrypts node disks at rest with platform keys; secrets use the KMS key
#trivy:ignore:AZU-0066 no Azure Policy assignments are managed here
#trivy:ignore:AZU-0041 the template sets cluster.public_endpoint: false (private API); when public, access needs Entra ID + Azure RBAC and azure.api_authorized_cidrs can limit the source IPs
resource "azurerm_kubernetes_cluster" "this" {
  name                                = local.cluster_name
  location                            = var.location
  resource_group_name                 = var.resource_group_name
  dns_prefix                          = local.cluster_name
  kubernetes_version                  = var.kubernetes_version
  node_resource_group                 = "${var.resource_group_name}-nodes"
  private_cluster_enabled             = !var.public_endpoint
  private_cluster_public_fqdn_enabled = !var.public_endpoint # public DNS name -> private IP, so kubectl works over the VPN
  oidc_issuer_enabled                 = true
  workload_identity_enabled           = true
  local_account_disabled              = true # Entra ID sign-in only; access is granted with Azure RBAC roles
  tags                                = local.common_tags

  dynamic "api_server_access_profile" {
    for_each = var.public_endpoint && length(var.api_authorized_cidrs) > 0 ? [1] : []
    content {
      authorized_ip_ranges = concat(var.api_authorized_cidrs, [for ip in var.nat_gateway_public_ips : "${ip}/32"]) # nodes reach the API from the NAT gateway
    }
  }

  default_node_pool {
    name                        = "default"
    vm_size                     = var.node_vm_size
    orchestrator_version        = var.kubernetes_version # nodes follow cluster.version; without it only the control plane upgrades
    os_disk_size_gb             = var.node_disk_size_gb
    vnet_subnet_id              = var.node_subnet_ids[0]
    zones                       = length(var.zones) > 0 ? var.zones : null
    auto_scaling_enabled        = true
    min_count                   = var.node_count_min
    max_count                   = var.node_count_max
    node_count                  = coalesce(var.node_count_desired, var.node_count_min)
    temporary_name_for_rotation = "rotate" # lets a vm_size change roll the pool instead of recreating the cluster
    tags                        = local.common_tags

    upgrade_settings {
      max_surge = "10%"
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.cluster.id]
  }

  azure_active_directory_role_based_access_control {
    tenant_id              = data.azurerm_client_config.current.tenant_id
    azure_rbac_enabled     = true
    admin_group_object_ids = var.admin_group_object_ids
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium" # the charts ship NetworkPolicies
    load_balancer_sku   = "standard"
    outbound_type       = var.nat_gateway_enabled ? "userAssignedNATGateway" : "loadBalancer"
    service_cidr        = var.service_cidr
    dns_service_ip      = cidrhost(var.service_cidr, 10)
    pod_cidr            = var.pod_cidr
  }

  key_management_service {
    key_vault_key_id         = azurerm_key_vault_key.secrets.id
    key_vault_network_access = "Public"
  }

  node_provisioning_profile {
    mode = "Manual" # classic node pool + cluster autoscaler, not Node Auto Provisioning
  }

  storage_profile {
    disk_driver_enabled         = true
    snapshot_controller_enabled = true # Azure Backup for AKS takes CSI snapshots
  }

  dynamic "oms_agent" {
    for_each = var.monitoring_enabled ? [1] : []
    content {
      log_analytics_workspace_id      = azurerm_log_analytics_workspace.this[0].id
      msi_auth_for_monitoring_enabled = true
    }
  }

  lifecycle {
    ignore_changes = [default_node_pool[0].node_count] # the autoscaler owns it

    precondition {
      condition     = terraform_data.endpoint_mode.output == var.public_endpoint
      error_message = "cluster.public_endpoint cannot change after the AKS cluster is created: Azure would delete and recreate the cluster. Set it back in infra.yaml. If no cluster exists yet, or a recreate is intended, run terragrunt apply -replace=terraform_data.endpoint_mode in the aks unit."
    }
  }

  depends_on = [time_sleep.rbac]
}

# MSI-auth Container Insights only ships data through a collection rule linked to the cluster.
resource "azurerm_monitor_data_collection_rule" "container_insights" {
  count               = var.monitoring_enabled ? 1 : 0
  name                = "MSCI-${var.location}-${local.cluster_name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  destinations {
    log_analytics {
      name                  = "ciworkspace"
      workspace_resource_id = azurerm_log_analytics_workspace.this[0].id
    }
  }

  data_flow {
    streams      = ["Microsoft-ContainerInsights-Group-Default"]
    destinations = ["ciworkspace"]
  }

  data_sources {
    extension {
      name           = "ContainerInsightsExtension"
      extension_name = "ContainerInsights"
      streams        = ["Microsoft-ContainerInsights-Group-Default"]
      extension_json = jsonencode({
        dataCollectionSettings = {
          interval               = "1m"
          namespaceFilteringMode = "Off"
          enableContainerLogV2   = true
        }
      })
    }
  }
}

resource "azurerm_monitor_data_collection_rule_association" "container_insights" {
  count                   = var.monitoring_enabled ? 1 : 0
  name                    = "ContainerInsightsExtension"
  target_resource_id      = azurerm_kubernetes_cluster.this.id
  data_collection_rule_id = azurerm_monitor_data_collection_rule.container_insights[0].id
}

resource "azurerm_monitor_diagnostic_setting" "control_plane" {
  count                      = var.monitoring_enabled ? 1 : 0
  name                       = "${local.cluster_name}-control-plane"
  target_resource_id         = azurerm_kubernetes_cluster.this.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this[0].id

  dynamic "enabled_log" {
    for_each = toset(var.monitoring_log_categories)
    content {
      category = enabled_log.value
    }
  }
}
