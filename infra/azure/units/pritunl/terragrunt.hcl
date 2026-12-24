locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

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
