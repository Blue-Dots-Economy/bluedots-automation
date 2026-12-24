locals {
  c     = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra = local.c.infra
}

terraform {
  source = "../../modules//network/"
}

inputs = {
  environment           = local.c.environment
  building_block        = local.c.building_block
  location              = local.c.location
  resource_group_name   = local.c.resource_group
  create_resource_group = try(local.infra.azure.create_resource_group, true)
  tags                  = local.c.tags

  create_network              = try(local.infra.network.create, true)
  existing_vnet_id            = try(local.infra.network.vnet_id, "")
  existing_aks_subnet_ids     = try(local.infra.network.aks_subnet_ids, [])
  existing_public_subnet_ids  = try(local.infra.network.public_subnet_ids, [])
  existing_postgres_subnet_id = try(local.infra.network.postgres_subnet_id, "")

  vnet_cidr           = try(local.infra.network.cidr, "10.0.0.0/16")
  subnet_config       = try(local.infra.azure.subnet_config, {})
  nat_gateway_enabled = try(local.infra.network.nat_gateway, true)
  ingress_cidr_blocks = try(local.infra.network.ingress_cidrs, ["0.0.0.0/0"])
}
