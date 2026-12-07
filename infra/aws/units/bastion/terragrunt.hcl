locals {
  global = yamldecode(file("${get_env("INSTANCE_DIR")}/global-values.yaml")).global
}

# Skip this unit in `terragrunt run --all` when bastion_enabled is false.
# Default true → not excluded → included (same as before). Individual
# `provision_infra.sh aws bastion` ignores this and always runs the unit.
exclude {
  if      = !try(local.global.bastion_enabled, true)
  actions = ["all"]
}

include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "environment" {
  path = "${get_terragrunt_dir()}/../../_common/bastion.hcl"
}
