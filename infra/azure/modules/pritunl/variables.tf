variable "environment" {
  description = "Environment name"
  type        = string
}

variable "building_block" {
  description = "Building block name"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group of this instance"
  type        = string
}

variable "vnet_cidr" {
  description = "VNet address space; always allowed for SSH"
  type        = string
}

variable "subnet_id" {
  description = "Subnet the VM joins"
  type        = string

  validation {
    condition     = var.subnet_id != ""
    error_message = "No subnet for this VM: network.subnet_config needs a public subnet (VPN) or an aks subnet (bastion)."
  }
}

variable "vm_size" {
  description = "VM size"
  type        = string
}

variable "authorized_keys" {
  description = "SSH public keys allowed to log in (bastion.authorized_keys)"
  type        = list(string)

  validation {
    condition     = length(var.authorized_keys) > 0
    error_message = "Azure VMs need at least one SSH key: set bastion.authorized_keys in infra.yaml."
  }

  validation {
    condition     = alltrue([for k in var.authorized_keys : can(regex("^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp(256|384|521)) AAAA[0-9A-Za-z+/]+={0,3}( .*)?$", k))])
    error_message = "bastion.authorized_keys holds a placeholder or malformed key; use real OpenSSH public keys."
  }
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}

variable "vpn_ingress_cidrs" {
  description = "Sources allowed on the OpenVPN port; each user's certificate is the access control"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "admin_ingress_cidrs" {
  description = "Extra sources for SSH + the admin UI; the VNet is always allowed"
  type        = list(string)
  default     = []
}
