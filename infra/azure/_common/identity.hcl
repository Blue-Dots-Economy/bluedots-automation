locals {
  c     = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra = local.c.infra
}

terraform {
  source = "../../modules//identity/"

  extra_arguments "serial" { # Azure rejects concurrent federated-credential writes on one identity
    commands  = ["apply", "destroy"]
    arguments = ["-parallelism=1"]
  }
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

dependency "storage" {
  config_path                             = "../storage"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    storage_account_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Storage/storageAccounts/mockaccount"
    app_container_scope = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Storage/storageAccounts/mockaccount/blobServices/default/containers/public"
  }
}

inputs = {
  environment         = local.c.environment
  building_block      = local.c.building_block
  location            = dependency.network.outputs.location
  resource_group_name = dependency.network.outputs.resource_group_name
  tags                = local.c.tags

  oidc_issuer_url          = dependency.aks.outputs.oidc_issuer_url
  service_account_subjects = try(local.infra.azure.service_account_subjects, ["system:serviceaccount:aggregator:aggregator-api", "system:serviceaccount:aggregator:aggregator-worker"])
  storage_account_id       = dependency.storage.outputs.storage_account_id
  app_container_scope      = dependency.storage.outputs.app_container_scope
}
