locals {
  c               = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra           = local.c.infra
  global_vars     = yamldecode(file("${get_env("INSTANCE_DIR")}/global-values.yaml"))
  aggregator_host = lookup(local.global_vars.global, "aggregator_host", "")
}

terraform {
  source = "../../modules//storage/"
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

  replication_type            = try(local.infra.azure.storage_replication, "ZRS")
  cors_allowed_origins        = local.aggregator_host != "" ? ["https://${local.aggregator_host}"] : []
  cors_max_age_seconds        = try(local.infra.storage.cors_max_age_seconds, 3000)
  campaign_export_expiry_days = lookup(local.global_vars.global, "campaignExportExpiryDays", 1)
  bulk_upload_retention_days  = try(local.infra.storage.bulk_upload_retention_days, 30)
  app_bucket_key              = try(local.infra.storage.app_bucket_key, "public")
  buckets                     = try(local.infra.storage.buckets, { public = { type = "private", cors_enabled = true } })
}
