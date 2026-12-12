locals {
  infra       = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  aws_region  = local.infra.region
}

download_dir = "${get_env("INSTANCE_DIR")}/.terragrunt-cache/${path_relative_to_include()}"  # units are shared; caches stay per instance

generate "backend" {
  path      = "backend.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  backend "s3" {
    # Environment variables required (exported by create_tf_backend.sh):
    # - TERRAFORM_BACKEND_BUCKET: S3 bucket name
    # - AWS_REGION: AWS region
    bucket  = "${get_env("TERRAFORM_BACKEND_BUCKET", "")}"
    key     = "${path_relative_to_include()}/terraform.tfstate"
    region  = "${get_env("AWS_REGION", "us-east-1")}"
    encrypt = true
    # State locking via an S3 conditional-write lock file (OpenTofu >= 1.10 /
    # Terraform >= 1.11) — no DynamoDB table required. Prevents concurrent
    # applies from corrupting shared state.
    use_lockfile = true
  }
}
EOF
}
