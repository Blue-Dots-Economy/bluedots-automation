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

variable "vnet_id" {
  description = "VNet the private DNS zone is linked to"
  type        = string
}

variable "delegated_subnet_id" {
  description = "Subnet delegated to Microsoft.DBforPostgreSQL/flexibleServers"
  type        = string

  validation {
    condition     = var.delegated_subnet_id != ""
    error_message = "Postgres needs a delegated subnet: add a subnet with type: postgres to network.subnet_config."
  }
}

variable "engine_version" {
  description = "Postgres major version"
  type        = string
  default     = "17"
}

variable "sku_name" {
  description = "Server SKU, e.g. B_Standard_B1ms (dev) or GP_Standard_D2ds_v5 (prod)"
  type        = string
  default     = "B_Standard_B1ms"
}

variable "storage_gb" {
  description = "Storage size; rounded up to the next size Flexible Server offers (minimum 32)"
  type        = number
  default     = 32
}

variable "auto_grow" {
  description = "Grow storage automatically when it runs low"
  type        = bool
  default     = true
}

variable "zone" {
  description = "Availability zone of the primary; null lets Azure pick"
  type        = string
  default     = null
}

variable "multi_az" {
  description = "Zone-redundant standby (prod HA)"
  type        = bool
  default     = false

  validation {
    condition     = !var.multi_az || !startswith(var.sku_name, "B_")
    error_message = "database.multi_az needs a General Purpose or Memory Optimized azure.database_sku; Burstable has no HA."
  }
}

variable "backup_retention_days" {
  description = "Automated backups + point-in-time restore window (7-35)"
  type        = number
  default     = 7

  validation {
    condition     = var.backup_retention_days >= 7 && var.backup_retention_days <= 35
    error_message = "database.backup_days must be between 7 and 35 on Azure."
  }
}

variable "admin_username" {
  description = "Admin login; Azure rejects azure_superuser, azure_pg_admin, admin, administrator, root, guest, public and pg_*"
  type        = string
  default     = "pgadmin"
}

variable "admin_password" {
  description = "Admin password (from secrets.yaml). Empty is accepted here so the module can be destroyed without it; the server requires it."
  type        = string
  sensitive   = true

  validation {
    condition = var.admin_password == "" || (length(var.admin_password) >= 8 && length(var.admin_password) <= 128 && length([
      for r in ["[A-Z]", "[a-z]", "[0-9]", "[^A-Za-z0-9]"] : r if can(regex(r, var.admin_password))
    ]) >= 3)
    error_message = "global.secrets.postgres.adminPassword in secrets.yaml must be 8-128 characters from at least 3 of: uppercase, lowercase, digits, symbols (Azure Flexible Server rule). Empty it and re-run deploy/generate_secrets.sh to get one."
  }
}

variable "force_ssl" {
  description = "Reject non-TLS connections (require_secure_transport)"
  type        = bool
  default     = false
}

variable "extensions" {
  description = "Extensions the apps create; Flexible Server only allows listed ones"
  type        = list(string)
  default     = ["VECTOR", "PG_PARTMAN", "POSTGIS", "PGCRYPTO", "CUBE", "EARTHDISTANCE", "PG_STAT_STATEMENTS"]
}

variable "deletion_protection" {
  description = "Put a CanNotDelete lock on the server"
  type        = bool
  default     = true
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
