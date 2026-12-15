locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

# Skip this unit in `terragrunt run --all` unless backup.enabled is true (missing = skipped).
exclude {
  if      = !try(local.infra.backup.enabled, false)
  actions = ["all"]
}

include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "environment" {
  path = "${get_terragrunt_dir()}/../../_common/backup.hcl"
}
