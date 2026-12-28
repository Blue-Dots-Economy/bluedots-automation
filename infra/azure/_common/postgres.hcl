locals {
  c          = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra      = local.c.infra
  db_enabled = try(local.infra.database.enabled, true)
  # deploy/generate_secrets.sh writes it. With database.enabled: false the unit still runs by name (plan, destroy), so a missing value is empty.
  admin_password = local.db_enabled ? yamldecode(file("${get_env("INSTANCE_DIR")}/secrets.yaml")).global.secrets.postgres.adminPassword : try(yamldecode(file("${get_env("INSTANCE_DIR")}/secrets.yaml")).global.secrets.postgres.adminPassword, "")
}

terraform {
  source = "../../modules//postgres/"

  # The delete lock is in this unit's state, so destroy would remove the lock and then the server. This stops it first.
  before_hook "deletion_protection" {
    commands = ["destroy"]
    execute  = ["bash", "-c", try(local.infra.database.deletion_protection, true) ? "echo 'ERROR: database.deletion_protection is on, so the Postgres server is not destroyed. Set it to false in infra.yaml, apply the postgres unit, then destroy again.' >&2; exit 1" : "true"]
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

inputs = {
  environment         = local.c.environment
  building_block      = local.c.building_block
  location            = dependency.network.outputs.location
  resource_group_name = dependency.network.outputs.resource_group_name
  tags                = local.c.tags

  vnet_id             = dependency.network.outputs.vnet_id
  delegated_subnet_id = dependency.network.outputs.postgres_subnet_id

  admin_username        = try(local.infra.database.admin_username, "pgadmin")
  admin_password        = local.admin_password
  engine_version        = try(local.infra.database.version, "17")
  sku_name              = try(local.infra.azure.database_sku, "B_Standard_B1ms")
  storage_gb            = try(local.infra.database.storage_gb, 32)
  zone                  = try(local.infra.azure.database_zone, null)
  multi_az              = try(local.infra.database.multi_az, false)
  backup_retention_days = try(local.infra.database.backup_days, 7)
  deletion_protection   = try(local.infra.database.deletion_protection, true)
  force_ssl             = try(local.infra.database.force_ssl, false)
}
