locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  location       = local.infra.region
  resource_group = try(local.infra.azure.resource_group, "") != "" ? local.infra.azure.resource_group : "${local.infra.name}-${local.infra.environment}-rg"
  tags           = try(local.infra.azure.tags, {})
}
