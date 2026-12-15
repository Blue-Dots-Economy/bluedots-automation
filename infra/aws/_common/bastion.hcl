locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  aws_region     = local.infra.region
  # Optional AWS key pair; null when access is granted via authorized_keys (the default path).
  key_name        = try(local.infra.aws.key_pair_name, null)
  authorized_keys = try(local.infra.bastion.authorized_keys, [])
  instance_type   = try(local.infra.aws.bastion_instance_type, "t3.medium")
}

terraform {
  source = "../../modules//bastion/"
}

dependency "network" {
  config_path                             = "../network"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    vpc_id                 = "vpc-dummy"
    vpc_cidr_block         = "10.0.0.0/16"
    private_eks_subnet_ids = ["subnet-dummy-1"]
  }
}

# Bastion needs the cluster name to create its EKS access entry. This makes the
# apply order: network → eks → bastion.
dependency "eks" {
  config_path                             = "../eks"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    cluster_name = "cluster-dummy"
  }
}

inputs = {
  environment     = local.environment
  building_block  = local.building_block
  aws_region      = local.aws_region
  vpc_id          = dependency.network.outputs.vpc_id
  vpc_cidr        = dependency.network.outputs.vpc_cidr_block
  subnet_id       = dependency.network.outputs.private_eks_subnet_ids[0]
  cluster_name    = dependency.eks.outputs.cluster_name
  instance_type   = local.instance_type
  key_name        = local.key_name
  authorized_keys = local.authorized_keys
  # Name of an IAM policy in this account attached as the permissions boundary on every role
  # this module creates. Optional: absent/empty attaches none. See modules/<m>/variables.tf.
  # try(..., null) not lookup(..., ""): null means the key is ABSENT (a
  # infra.yaml written before the boundary existed), "" means an
  # operator deliberately chose no boundary. Both attach nothing, but only the
  # first is a mistake — the module warns on it via a check block.
  permissions_boundary_policy_name = try(local.infra.aws.permissions_boundary_policy_name, null)
}
