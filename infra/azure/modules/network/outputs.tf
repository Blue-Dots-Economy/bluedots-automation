output "resource_group_name" {
  description = "Resource group of this instance"
  value       = local.resource_group_name
}

output "location" {
  description = "Azure region"
  value       = var.location
}

output "vnet_id" {
  description = "VNet id"
  value       = var.create_network ? azurerm_virtual_network.vnet[0].id : var.existing_vnet_id
}

output "vnet_cidr" {
  description = "First address space of the VNet"
  value       = var.create_network ? var.vnet_cidr : data.azurerm_virtual_network.existing[0].address_space[0]
}

output "subnets" {
  description = "Created subnets by logical name"
  value = {
    for k, s in azurerm_subnet.this : k => {
      id         = s.id
      cidr_block = local.subnet_cidrs[k]
      type       = var.subnet_config[k].type
    }
  }
}

output "aks_subnet_ids" {
  description = "Subnet ids for the AKS nodes"
  value       = var.create_network ? [for k in local.subnets_of["aks"] : azurerm_subnet.this[k].id] : var.existing_aks_subnet_ids
}

output "aks_subnet_cidrs" {
  description = "CIDR blocks of the AKS node subnets (created network only)"
  value       = [for k in local.subnets_of["aks"] : local.subnet_cidrs[k]]
}

output "public_subnet_ids" {
  description = "Public subnet ids (VPN host)"
  value       = var.create_network ? [for k in local.subnets_of["public"] : azurerm_subnet.this[k].id] : var.existing_public_subnet_ids
}

output "private_subnet_ids" {
  description = "Private subnet ids"
  value       = [for k in local.subnets_of["private"] : azurerm_subnet.this[k].id]
}

output "postgres_subnet_id" {
  description = "Subnet delegated to Postgres Flexible Server, or empty"
  value       = var.create_network ? try(azurerm_subnet.this[local.subnets_of["postgres"][0]].id, "") : var.existing_postgres_subnet_id
}

output "nat_gateway_id" {
  description = "NAT gateway id, or null"
  value       = try(azurerm_nat_gateway.nat[0].id, null)
}

output "nat_gateway_public_ips" {
  description = "Outbound public IPs of the cluster; whitelist these at MSG91 and for the Google server key"
  value       = azurerm_public_ip.nat[*].ip_address
}
