locals {
  environment_name = "${var.building_block}-${var.environment}"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)

  resource_group_name = var.create_resource_group ? azurerm_resource_group.this[0].name : data.azurerm_resource_group.this[0].name

  vnet_prefix = tonumber(split("/", var.vnet_cidr)[1])
  subnet_cidrs = {
    for k, v in var.subnet_config : k => cidrsubnet(var.vnet_cidr, v.prefix_length - local.vnet_prefix, v.cidr_netnum)
  }

  # Same overlap check as the AWS network module: integer [start, start+size) ranges per block.
  subnet_ranges = {
    for k, c in local.subnet_cidrs : k => {
      start = (
        tonumber(split(".", cidrhost(c, 0))[0]) * 16777216 +
        tonumber(split(".", cidrhost(c, 0))[1]) * 65536 +
        tonumber(split(".", cidrhost(c, 0))[2]) * 256 +
        tonumber(split(".", cidrhost(c, 0))[3])
      )
      size = pow(2, 32 - tonumber(split("/", c)[1]))
    }
  }
  subnet_keys = keys(var.subnet_config)
  subnet_overlaps = flatten([
    for i, ka in local.subnet_keys : [
      for j, kb in local.subnet_keys :
      "${ka} <-> ${kb}"
      if i < j &&
      local.subnet_ranges[ka].start < local.subnet_ranges[kb].start + local.subnet_ranges[kb].size &&
      local.subnet_ranges[kb].start < local.subnet_ranges[ka].start + local.subnet_ranges[ka].size
    ]
  ])

  subnets_of  = { for t in ["public", "private", "aks", "postgres"] : t => sort([for k, v in var.subnet_config : k if v.type == t]) }
  nat_subnets = var.create_network && var.nat_gateway_enabled ? toset(concat(local.subnets_of["aks"], local.subnets_of["private"])) : toset([])
}

resource "azurerm_resource_group" "this" {
  count    = var.create_resource_group ? 1 : 0
  name     = var.resource_group_name
  location = var.location
  tags     = local.common_tags
}

data "azurerm_resource_group" "this" {
  count = var.create_resource_group ? 0 : 1
  name  = var.resource_group_name
}

resource "azurerm_virtual_network" "vnet" {
  count               = var.create_network ? 1 : 0
  name                = "${local.environment_name}-vnet"
  location            = var.location
  resource_group_name = local.resource_group_name
  address_space       = [var.vnet_cidr]
  tags                = local.common_tags
}

data "azurerm_virtual_network" "existing" {
  count               = var.create_network ? 0 : 1
  name                = element(split("/", var.existing_vnet_id), 8)
  resource_group_name = element(split("/", var.existing_vnet_id), 4)
}

resource "azurerm_subnet" "this" {
  for_each             = var.create_network ? var.subnet_config : {}
  name                 = "${local.environment_name}-${each.key}-subnet"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.vnet[0].name
  address_prefixes     = [local.subnet_cidrs[each.key]]

  dynamic "delegation" {
    for_each = each.value.type == "postgres" ? [1] : []
    content {
      name = "postgres-flexible"
      service_delegation {
        name    = "Microsoft.DBforPostgreSQL/flexibleServers"
        actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
      }
    }
  }

  lifecycle {
    precondition {
      condition     = length(local.subnet_overlaps) == 0
      error_message = "subnet_config has overlapping CIDR blocks: ${join(", ", local.subnet_overlaps)}. Adjust cidr_netnum / prefix_length so the blocks do not intersect."
    }
  }
}

# ── Outbound: one NAT gateway with a static IP (whitelist it at SMS/map vendors) ──

resource "azurerm_public_ip" "nat" {
  count               = length(local.nat_subnets) > 0 ? 1 : 0
  name                = "${local.environment_name}-nat-ip"
  location            = var.location
  resource_group_name = local.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.common_tags
}

resource "azurerm_nat_gateway" "nat" {
  count               = length(local.nat_subnets) > 0 ? 1 : 0
  name                = "${local.environment_name}-nat-gw"
  location            = var.location
  resource_group_name = local.resource_group_name
  sku_name            = "Standard"
  tags                = local.common_tags
}

resource "azurerm_nat_gateway_public_ip_association" "nat" {
  count                = length(local.nat_subnets) > 0 ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.nat[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "nat" {
  for_each       = local.nat_subnets
  subnet_id      = azurerm_subnet.this[each.key].id
  nat_gateway_id = azurerm_nat_gateway.nat[0].id
}

# ── NSGs: ingress LB traffic to the nodes, Postgres only from the node subnets ──

resource "azurerm_network_security_group" "aks" {
  count               = var.create_network && length(local.subnets_of["aks"]) > 0 ? 1 : 0
  name                = "${local.environment_name}-aks-nsg"
  location            = var.location
  resource_group_name = local.resource_group_name
  tags                = local.common_tags

  # The ingress LB keeps the client source IP (externalTrafficPolicy: Local), so the node NSG must allow it.
  security_rule {
    name                    = "allow-http-https"
    priority                = 100
    direction               = "Inbound"
    access                  = "Allow"
    protocol                = "Tcp"
    source_port_range       = "*"
    destination_port_ranges = ["80", "443"]
    #trivy:ignore:AZU-0047 Kong's public 80/443; narrow with network.ingress_cidrs
    source_address_prefixes    = var.ingress_cidr_blocks
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "aks" {
  for_each                  = var.create_network ? toset(local.subnets_of["aks"]) : toset([])
  subnet_id                 = azurerm_subnet.this[each.key].id
  network_security_group_id = azurerm_network_security_group.aks[0].id
}

resource "azurerm_network_security_group" "postgres" {
  count               = var.create_network && length(local.subnets_of["postgres"]) > 0 ? 1 : 0
  name                = "${local.environment_name}-postgres-nsg"
  location            = var.location
  resource_group_name = local.resource_group_name
  tags                = local.common_tags

  security_rule {
    name                       = "allow-postgres-from-aks"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "5432"
    source_address_prefixes    = [for k in local.subnets_of["aks"] : local.subnet_cidrs[k]]
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-postgres-subnet" # HA primary/standby replication
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefixes    = [for k in local.subnets_of["postgres"] : local.subnet_cidrs[k]]
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "deny-vnet-other"
    priority                   = 4000
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "postgres" {
  for_each                  = var.create_network ? toset(local.subnets_of["postgres"]) : toset([])
  subnet_id                 = azurerm_subnet.this[each.key].id
  network_security_group_id = azurerm_network_security_group.postgres[0].id
}
