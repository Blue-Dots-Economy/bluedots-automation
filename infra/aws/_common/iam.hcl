locals {
  infra          = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  environment    = local.infra.environment
  building_block = local.infra.name
  aws_region     = local.infra.region
}

terraform {
  source = "../../modules//iam/"
}

dependency "eks" {
  config_path                             = "../eks"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B716D3041E"
    oidc_provider     = "oidc.eks.us-east-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B716D3041E"
  }
}

dependency "storage" {
  config_path                             = "../storage"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    buckets = {
      public  = { id = "dummy-public-bucket", arn = "arn:aws:s3:::dummy-public-bucket", domain = "dummy-public-bucket.s3.amazonaws.com", type = "public" }
      private = { id = "dummy-private-bucket", arn = "arn:aws:s3:::dummy-private-bucket", domain = "dummy-private-bucket.s3.amazonaws.com", type = "private" }
    }
    storage_bucket_public  = "dummy-public-bucket"
    storage_bucket_private = "dummy-private-bucket"
  }
}

inputs = {
  environment            = local.environment
  building_block         = local.building_block
  aws_region             = local.aws_region
  oidc_provider_arn      = dependency.eks.outputs.oidc_provider_arn
  oidc_provider          = dependency.eks.outputs.oidc_provider
  storage_bucket_public  = dependency.storage.outputs.storage_bucket_public
  storage_bucket_private = try(dependency.storage.outputs.storage_bucket_private, "")
  # Subjects allowed to assume the single app_sa role.
  service_account_subjects = try(local.infra.aws.service_account_subjects, [
    "system:serviceaccount:app:app-sa"
  ])
  # Name of an IAM policy in this account attached as the permissions boundary on every role
  # this module creates. Optional: absent/empty attaches none. See modules/<m>/variables.tf.
  # try(..., null) not lookup(..., ""): null means the key is ABSENT (a
  # infra.yaml written before the boundary existed), "" means an
  # operator deliberately chose no boundary. Both attach nothing, but only the
  # first is a mistake — the module warns on it via a check block.
  permissions_boundary_policy_name = try(local.infra.aws.permissions_boundary_policy_name, null)
}
