variable "base_location" {
  description = "Instance folder holding cloud-values.yaml"
  type        = string
}

variable "set_values_script" {
  description = "Path to set-yaml-values.py (shared with the AWS output-file module)"
  type        = string
}

variable "signals_public_hosts" {
  description = "Signals hostnames; the first is the public host"
  type        = list(string)
  validation {
    condition     = length(var.signals_public_hosts) > 0
    error_message = "global.signals_public_hosts in global-values.yaml must list at least one host."
  }
}

variable "signals_host_bindings" {
  description = "Host to <network>/<domain> bindings"
  type        = string
  default     = ""
}

variable "signals_network" {
  description = "Network served by this deployment"
  type        = string
}

variable "signals_allowed_origins" {
  description = "Signals CORS origins"
  type        = string
}

variable "workload_identity_client_id" {
  description = "Client id of the app managed identity (aggregator api/worker)"
  type        = string
}

variable "storage_account_name" {
  description = "App storage account"
  type        = string
}

variable "storage_container" {
  description = "App container (bulk uploads, campaign exports)"
  type        = string
}

variable "blob_endpoint" {
  description = "Blob endpoint of the app storage account"
  type        = string
}

variable "postgres_host" {
  description = "Flexible Server FQDN; empty when database.enabled is false"
  type        = string
  default     = ""
}

variable "postgres_admin_user" {
  description = "Flexible Server admin login used by the bootstrap Job"
  type        = string
  default     = ""
}

variable "vnet_cidr" {
  description = "VNet CIDR; Kong trusts X-Forwarded-For only from here"
  type        = string
}
