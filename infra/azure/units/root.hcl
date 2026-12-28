locals {
  infra = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
}

download_dir = "${get_env("INSTANCE_DIR")}/.terragrunt-cache/${path_relative_to_include()}" # units are shared; caches stay per instance

generate "backend" {
  path      = "backend.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  backend "azurerm" {
    # Exported by create_tf_backend.sh (tf.sh)
    resource_group_name  = "${get_env("TF_BACKEND_RESOURCE_GROUP", "")}"
    storage_account_name = "${get_env("TF_BACKEND_STORAGE_ACCOUNT", "")}"
    container_name       = "tfstate"
    key                  = "${path_relative_to_include()}/terraform.tfstate"
    use_azuread_auth     = true
  }
}
EOF
}

generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
provider "azurerm" {
  features {}
  subscription_id     = "${try(local.infra.azure.subscription_id, "")}"
  storage_use_azuread = true
}
EOF
}
