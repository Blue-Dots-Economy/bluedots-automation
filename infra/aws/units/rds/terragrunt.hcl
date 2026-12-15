locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

exclude {
  if      = !try(local.infra.database.enabled, true) # infra.yaml database.enabled: false skips RDS
  actions = ["all"]
}

include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "environment" {
  path = "${get_terragrunt_dir()}/../../_common/rds.hcl"
}
