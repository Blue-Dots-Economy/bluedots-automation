locals {
  c           = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra       = local.c.infra
  global_vars = yamldecode(file("${get_env("INSTANCE_DIR")}/global-values.yaml"))
  db_enabled  = try(local.infra.database.enabled, true)

  signals_public_hosts    = local.global_vars.global.signals_public_hosts
  signals_allowed_origins = join(",", concat(["http://localhost:8080", "http://127.0.0.1:8080"], [for h in local.signals_public_hosts : "https://${h}"]))
}

terraform {
  source = "../../modules//output-file/"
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

dependency "identity" {
  config_path                             = "../identity"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    app_sa_client_id = "00000000-0000-0000-0000-000000000000"
  }
}

dependency "storage" {
  config_path                             = "../storage"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    storage_account_name = "mockaccount"
    app_container        = "public"
    blob_endpoint        = "https://mockaccount.blob.core.windows.net/"
  }
}

dependency "postgres" {
  config_path                             = "../postgres"
  skip_outputs                            = !local.db_enabled # no managed Postgres: cloud-values gets no host
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    db_address     = "common-services-postgresql.common-services.svc.cluster.local"
    admin_username = "pgadmin"
  }
}

inputs = {
  base_location     = get_env("INSTANCE_DIR") # cloud-values.yaml is written here
  set_values_script = "${get_repo_root()}/infra/aws/modules/output-file/set-yaml-values.py"

  signals_public_hosts    = local.signals_public_hosts
  signals_host_bindings   = try(local.global_vars.global.signals_host_bindings, "")
  signals_network         = try(local.global_vars.global.network, "orange_dot")
  signals_allowed_origins = local.signals_allowed_origins

  workload_identity_client_id = dependency.identity.outputs.app_sa_client_id
  storage_account_name        = dependency.storage.outputs.storage_account_name
  storage_container           = dependency.storage.outputs.app_container
  blob_endpoint               = dependency.storage.outputs.blob_endpoint
  postgres_host               = local.db_enabled ? dependency.postgres.outputs.db_address : ""
  postgres_admin_user         = local.db_enabled ? dependency.postgres.outputs.admin_username : ""
  vnet_cidr                   = dependency.network.outputs.vnet_cidr
}
