locals {
  c     = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra = local.c.infra
}

terraform {
  source = "../../modules//backup/"
}

dependency "network" {
  config_path                             = "../network"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    resource_group_name = "mock-rg"
    location            = "centralindia"
    vnet_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet"
    vnet_cidr           = "10.0.0.0/16"
    aks_subnet_ids      = ["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/aks"]
    public_subnet_ids   = ["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/public"]
    postgres_subnet_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/postgres"
  }
}

dependency "aks" {
  config_path                             = "../aks"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    cluster_name                  = "mock-cluster"
    cluster_id                    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.ContainerService/managedClusters/mock-cluster"
    oidc_issuer_url               = "https://oidc.example.invalid/mock/"
    cluster_identity_principal_id = "00000000-0000-0000-0000-000000000000"
  }
}

inputs = {
  environment         = local.c.environment
  building_block      = local.c.building_block
  location            = dependency.network.outputs.location
  resource_group_name = dependency.network.outputs.resource_group_name
  tags                = local.c.tags

  cluster_id                    = dependency.aks.outputs.cluster_id
  cluster_identity_principal_id = dependency.aks.outputs.cluster_identity_principal_id
  backup_schedule               = try(local.infra.backup.schedule, "")
  backup_retention_days         = try(local.infra.backup.retention_days, 0)
  backup_vault_lock             = try(local.infra.backup.vault_lock, true)
  backup_force_destroy          = try(local.infra.backup.force_destroy, false)
  excluded_namespaces           = try(local.infra.backup.excluded_namespaces, [])
}
