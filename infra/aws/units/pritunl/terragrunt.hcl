locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

# Skip this unit in `terragrunt run --all` when vpn.enabled is false.
# Default true → not excluded → included (same as before). Individual
# `provision_infra.sh aws pritunl` ignores this and always runs the unit.
exclude {
  if      = !try(local.infra.vpn.enabled, true)
  actions = ["all"]
}

include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "environment" {
  path = "${get_terragrunt_dir()}/../../_common/pritunl.hcl"
}
