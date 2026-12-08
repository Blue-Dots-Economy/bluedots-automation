locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  aws_region     = local.infra.region

  secrets_file = "${get_env("INSTANCE_DIR")}/secrets.yaml" # ../generate_secrets.sh writes it; SOPS or plain
  db_enabled   = try(local.infra.database.enabled, true)
  secrets_raw  = local.db_enabled ? file(local.secrets_file) : ""
  admin_password = !local.db_enabled ? "" : (length(regexall("(?m)^sops:", local.secrets_raw)) > 0
    ? yamldecode(sops_decrypt_file(local.secrets_file)).global.secrets.postgres.adminPassword
  : yamldecode(local.secrets_raw).global.secrets.postgres.adminPassword)
}

terraform {
  source = "../../modules//rds/"
}

# Private subnets for the DB subnet group + the VPC.
dependency "network" {
  config_path                            = "../network"
  mock_outputs_merge_strategy_with_state = "shallow"
  mock_outputs = {
    vpc_id             = "vpc-dummy"
    private_subnet_ids = ["subnet-dummy-1", "subnet-dummy-2"]
  }
}

# EKS cluster security group — the only source allowed to reach Postgres on 5432.
# Managed node ENIs carry this SG, so this covers node→RDS traffic without extra plumbing.
dependency "eks" {
  config_path                            = "../eks"
  mock_outputs_merge_strategy_with_state = "shallow"
  mock_outputs = {
    cluster_security_group_id = "sg-dummy"
  }
}

inputs = {
  environment    = local.environment
  building_block = local.building_block
  aws_region     = local.aws_region

  vpc_id                     = dependency.network.outputs.vpc_id
  subnet_ids                 = dependency.network.outputs.private_subnet_ids
  allowed_security_group_ids = [dependency.eks.outputs.cluster_security_group_id]

  master_username = try(local.infra.database.admin_username, "postgres")
  master_password = local.admin_password

  # Sizing / engine — set in infra.yaml under database (+ aws.database_instance_class)
  engine_version        = try(local.infra.database.version, "17")
  instance_class        = try(local.infra.aws.database_instance_class, "db.t4g.micro")
  allocated_storage     = try(local.infra.database.storage_gb, 20)
  max_allocated_storage = try(local.infra.database.max_storage_gb, 0)
  multi_az              = try(local.infra.database.multi_az, false)
  backup_retention_days = try(local.infra.database.backup_days, 7)
  deletion_protection   = try(local.infra.database.deletion_protection, true)
  skip_final_snapshot   = try(local.infra.database.skip_final_snapshot, false)
  force_ssl             = try(local.infra.database.force_ssl, false)
}
