locals {
  c     = read_terragrunt_config("${get_terragrunt_dir()}/../../_common/locals.hcl").locals
  infra = local.c.infra
}

terraform {
  source = "../../modules//aks/"
}

dependency "network" {
  config_path                             = "../network"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    resource_group_name    = "mock-rg"
    location               = "centralindia"
    vnet_id                = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet"
    vnet_cidr              = "10.0.0.0/16"
    aks_subnet_ids         = ["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/aks"]
    public_subnet_ids      = ["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/public"]
    postgres_subnet_id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/mock-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/postgres"
    nat_gateway_public_ips = []
  }
}

inputs = {
  environment         = local.c.environment
  building_block      = local.c.building_block
  location            = dependency.network.outputs.location
  resource_group_name = dependency.network.outputs.resource_group_name
  tags                = local.c.tags

  vnet_id             = dependency.network.outputs.vnet_id
  node_subnet_ids     = dependency.network.outputs.aks_subnet_ids
  nat_gateway_enabled = try(local.infra.network.create, true) && try(local.infra.network.nat_gateway, true) # an existing VNet egresses via the load balancer

  kubernetes_version     = try(local.infra.cluster.version, "") != "" ? local.infra.cluster.version : null
  node_vm_size           = try(local.infra.azure.node_vm_size, "Standard_D4as_v5")
  node_disk_size_gb      = try(local.infra.cluster.node_disk_gb, 40)
  node_count_min         = try(local.infra.cluster.nodes_min, 2)
  node_count_max         = try(local.infra.cluster.nodes_max, 6)
  node_count_desired     = try(local.infra.cluster.nodes_desired, null)
  zones                  = try(local.infra.azure.zones, [])
  public_endpoint        = try(local.infra.cluster.public_endpoint, false)
  api_authorized_cidrs   = try(local.infra.azure.api_authorized_cidrs, [])
  nat_gateway_public_ips = try(dependency.network.outputs.nat_gateway_public_ips, [])
  admin_group_object_ids = try(local.infra.azure.admin_group_object_ids, [])

  monitoring_enabled        = try(local.infra.azure.monitor.enabled, true)
  monitoring_log_categories = try(local.infra.azure.monitor.log_categories, ["kube-apiserver", "kube-controller-manager", "kube-scheduler"])
  monitoring_retention_days = try(local.infra.azure.monitor.log_retention_days, 30)
}
