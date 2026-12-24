locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

exclude {
  if      = !try(local.infra.database.enabled, true) # database.enabled: false skips Flexible Server
  actions = ["all"]
}

include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "environment" {
  path = "${get_terragrunt_dir()}/../../_common/postgres.hcl"
}
