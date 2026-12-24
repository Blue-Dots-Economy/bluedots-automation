variable "environment" {
  description = "Environment name"
  type        = string
}

variable "building_block" {
  description = "Building block name"
  type        = string
}

variable "location" {
  description = "Azure region, e.g. centralindia"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group for every resource of this instance"
  type        = string
}

variable "create_resource_group" {
  description = "Create the resource group (true) or use an existing one (false)"
  type        = bool
  default     = true
}

variable "create_network" {
  description = "Create a new VNet (true) or use an existing one (false)"
  type        = bool
  default     = true
}

variable "existing_vnet_id" {
  description = "Existing VNet id when create_network is false"
  type        = string
  default     = ""
}

variable "existing_aks_subnet_ids" {
  description = "Existing AKS node subnet ids when create_network is false"
  type        = list(string)
  default     = []
}

variable "existing_public_subnet_ids" {
  description = "Existing public subnet ids (VPN host) when create_network is false"
  type        = list(string)
  default     = []
}

variable "existing_postgres_subnet_id" {
  description = "Existing subnet delegated to Microsoft.DBforPostgreSQL/flexibleServers when create_network is false"
  type        = string
  default     = ""
}

variable "vnet_cidr" {
  description = "Address space of the VNet"
  type        = string
  default     = "10.0.0.0/16"
}

variable "subnet_config" {
  description = <<-EOT
    Map of logical subnet name to configuration. type is one of:
    public (VPN host), aks (cluster nodes and the bastion), postgres (delegated to Flexible Server) or private.
    Each block is cidrsubnet(vnet_cidr, prefix_length - vnet prefix, cidr_netnum); prefix_length defaults to 24.
  EOT
  type = map(object({
    type          = string
    cidr_netnum   = number
    prefix_length = optional(number, 24)
  }))

  validation {
    condition     = alltrue([for v in values(var.subnet_config) : contains(["public", "private", "aks", "postgres"], v.type)])
    error_message = "subnet_config type must be public, private, aks or postgres."
  }

  validation {
    condition     = length([for v in values(var.subnet_config) : v if v.type == "postgres"]) <= 1
    error_message = "subnet_config can hold at most one postgres subnet."
  }

  validation {
    condition     = !var.create_network || length([for v in values(var.subnet_config) : v if v.type == "aks"]) > 0
    error_message = "subnet_config needs a subnet with type: aks for the cluster nodes (an AWS-shaped infra.yaml has none)."
  }
}

variable "nat_gateway_enabled" {
  description = "Create a NAT gateway for outbound traffic from the aks and private subnets"
  type        = bool
  default     = true
}

variable "ingress_cidr_blocks" {
  description = "Sources allowed to reach the ingress load balancer on 80/443"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
