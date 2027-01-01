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

variable "replication_type" {
  description = "Storage account replication: LRS, ZRS, GRS or GZRS"
  type        = string
  default     = "ZRS"
}

variable "buckets" {
  description = "Containers by key (the container name); type private or public (anonymous blob read)"
  type = map(object({
    type               = optional(string, "private")
    cors_enabled       = optional(bool, false)
    versioning_enabled = optional(bool, false)
  }))

  validation {
    condition     = alltrue([for v in values(var.buckets) : contains(["private", "public"], v.type)])
    error_message = "storage.buckets type must be private or public."
  }

  validation {
    condition     = alltrue([for k in keys(var.buckets) : can(regex("^[a-z0-9](-?[a-z0-9])+$", k)) && length(k) >= 3 && length(k) <= 63])
    error_message = "storage.buckets keys are container names: 3-63 lowercase letters, digits and single hyphens."
  }
}

variable "app_bucket_key" {
  description = "Key of the container the apps write to"
  type        = string
  default     = "public"
}

variable "cors_allowed_origins" {
  description = "Origins allowed by the blob CORS rule (never *); empty = no CORS rule"
  type        = list(string)
  default     = []
}

variable "cors_allowed_methods" {
  description = "Methods allowed by the blob CORS rule"
  type        = list(string)
  default     = ["GET", "HEAD", "PUT", "POST"]
}

variable "cors_max_age_seconds" {
  description = "Browser cache time of the CORS preflight"
  type        = number
  default     = 3000
}

variable "campaign_export_expiry_days" {
  description = "Delete blobs under campaign_export_prefix after this many days; 0 drops the rule"
  type        = number
  default     = 1
}

variable "campaign_export_prefix" {
  description = "Blob name prefix of the campaign exports"
  type        = string
  default     = "campaign-exports/"

  validation {
    condition     = var.campaign_export_prefix != ""
    error_message = "campaign_export_prefix must not be empty: an empty prefix matches the whole container."
  }
}

variable "bulk_upload_retention_days" {
  description = "Delete blobs under bulk_upload_prefix after this many days; 0 drops the rule"
  type        = number
  default     = 30
}

variable "bulk_upload_prefix" {
  description = "Blob name prefix of the bulk uploads"
  type        = string
  default     = "bulk-uploads/"

  validation {
    condition     = var.bulk_upload_prefix != ""
    error_message = "bulk_upload_prefix must not be empty: an empty prefix matches the whole container."
  }
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
