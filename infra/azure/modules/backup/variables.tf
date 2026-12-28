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

variable "cluster_id" {
  description = "AKS cluster to back up"
  type        = string
}

variable "cluster_identity_principal_id" {
  description = "Control-plane identity of the cluster; it writes disk snapshots into the snapshot resource group"
  type        = string
}

variable "backup_schedule" {
  description = "ISO 8601 repeating interval, e.g. R/2025-01-01T18:30:00+00:00/P1D (daily 00:00 IST); no default on purpose"
  type        = string
  default     = ""
}

variable "backup_retention_days" {
  description = "Days each recovery point is kept (1-360); no default on purpose"
  type        = number
  default     = 0
}

variable "backup_vault_lock" {
  description = "Immutability on the vault (Unlocked: recovery points cannot be deleted early, and the setting can still be turned off)"
  type        = bool
  default     = true
}

variable "backup_force_destroy" {
  description = "Turn soft delete off so destroying the unit also deletes recovery points (throwaway instances)"
  type        = bool
  default     = false
}

variable "excluded_namespaces" {
  description = "Namespaces left out of the backup"
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
