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

variable "oidc_issuer_url" {
  description = "AKS OIDC issuer the federated credentials trust"
  type        = string
}

variable "service_account_subjects" {
  description = "Service accounts allowed to act as the app identity, as system:serviceaccount:<namespace>:<name>"
  type        = list(string)

  validation {
    condition     = alltrue([for s in var.service_account_subjects : can(regex("^system:serviceaccount:[a-z0-9-]+:[a-z0-9-]+$", s))])
    error_message = "service_account_subjects must look like system:serviceaccount:<namespace>:<name>."
  }
}

variable "storage_account_id" {
  description = "Storage account id; the identity may create user delegation keys on it (signed links)"
  type        = string
}

variable "app_container_scope" {
  description = "Scope of the app container; the identity gets read/write on it only"
  type        = string
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
