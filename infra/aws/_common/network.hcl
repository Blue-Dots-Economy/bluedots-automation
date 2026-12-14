locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  aws_region     = local.infra.region
  create_network = try(local.infra.network.create, true)
}

terraform {
  source = "../../modules//network/"
}

inputs = {
  environment    = local.environment
  building_block = local.building_block
  aws_region     = local.aws_region
  create_network = local.create_network

  # Optional: join an existing VPC (create_network = false); subnet_config then holds only this cluster's own private subnets
  vpc_id             = try(local.infra.network.vpc_id, "")
  private_subnet_ids = try(local.infra.network.private_subnet_ids, [])
  public_subnet_ids  = try(local.infra.network.public_subnet_ids, [])

  # VPC CIDR (optional override; ignored when joining an existing VPC)
  vpc_cidr = try(local.infra.network.cidr, "10.0.0.0/16")

  # Subnet definitions — set in infra.yaml under network.subnet_config
  subnet_config = try(local.infra.network.subnet_config, local.create_network ? {
    public-a = { type = "public", availability_zone = "a", cidr_netnum = 0 }
    public-b = { type = "public", availability_zone = "b", cidr_netnum = 1 }
  } : {})

  # NAT Gateway (optional override — default false; set true only if private subnets need internet egress)
  nat_gateway_enabled = try(local.infra.network.nat_gateway, false)

  # Security group ingress (optional override)
  ingress_cidr_blocks = try(local.infra.network.ingress_cidrs, ["0.0.0.0/0"])
}
