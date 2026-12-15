locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  aws_region     = local.infra.region
}

terraform {
  source = "../../modules//backup/"
}

# The only dependency: the cluster ARN this plan protects.
dependency "eks" {
  config_path                             = "../eks"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    cluster_arn = "arn:aws:eks:ap-south-1:000000000000:cluster/dummy"
  }
}

inputs = {
  environment    = local.environment
  building_block = local.building_block
  aws_region     = local.aws_region

  eks_cluster_arn = dependency.eks.outputs.cluster_arn

  permissions_boundary_policy_name = try(local.infra.aws.permissions_boundary_policy_name, null)

  # backup.schedule / backup.retention_days have NO real default here — try() only keeps
  # `terragrunt run --all` from erroring on environments where backup.enabled is still false and
  # these keys don't exist in infra.yaml yet. Once backup.enabled is true, the module's
  # own precondition rejects "" / 0 with a clear message.
  backup_schedule           = try(local.infra.backup.schedule, "")
  backup_retention_days     = try(local.infra.backup.retention_days, 0)
  backup_min_retention_days = try(local.infra.backup.min_retention_days, 7)
  backup_max_retention_days = try(local.infra.backup.max_retention_days, 35)
  backup_vault_lock         = try(local.infra.backup.vault_lock, true)
  backup_force_destroy      = try(local.infra.backup.force_destroy, false)
  backup_start_window       = try(local.infra.backup.start_window, 60)
  backup_completion_window  = try(local.infra.backup.completion_window, 300)
  backup_enable_s3          = try(local.infra.backup.include_s3, false)
}
