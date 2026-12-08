variable "base_location" {
  description = "Absolute path of the terragrunt unit directory (used as the anchor for the generated yaml file location)"
  type        = string
}

variable "cloud_storage_region" {
  description = "AWS region for all resources"
  type        = string
}

# ─── Signals hosts (host-routed served binding, PR #23) ─────────────────────
variable "signals_public_hosts" {
  description = "All FQDNs the signals release serves (UI + /api). The SOLE source of served hostnames: one host = single domain, several = multi-domain. No legacy single-host fallback."
  type        = list(string)

  validation {
    condition     = length(var.signals_public_hosts) > 0
    error_message = "signals_public_hosts must list at least one hostname (set it in global-values.yaml)."
  }
}

variable "signals_host_bindings" {
  description = "Host -> \"<network>/<domain>\" map for host-routed served binding. Empty = single-host mode (ui.hostBindings omitted entirely)."
  type        = string
  default     = ""
}

variable "signals_network" {
  description = "Network this cluster serves: drives NETWORK_CONFIG_LOCAL_FILE, the schema mount, and VITE_NETWORK_NAME."
  type        = string
  default     = "orange_dot"
}

variable "signals_allowed_origins" {
  description = "Precomputed CORS ALLOWED_ORIGINS (localhost dev + https://<each public host>)."
  type        = string
  default     = "http://localhost:8080,http://127.0.0.1:8080"
}

# -----------------------------------------------------------------------------
# IAM (IRSA)
# -----------------------------------------------------------------------------
# Single app IRSA role, annotated onto the aggregator api/worker ServiceAccounts.
variable "app_sa_role_arn" {
  type    = string
  default = ""
}

# -----------------------------------------------------------------------------
# Storage (S3)
# -----------------------------------------------------------------------------
# Single public bucket the aggregator writes to.
variable "storage_bucket_public" {
  type    = string
  default = ""
}

# -----------------------------------------------------------------------------
# RDS (managed Postgres) — endpoint hostname from the rds module
# -----------------------------------------------------------------------------
variable "postgres_host" {
  description = "RDS endpoint hostname (no port). Replaces the in-cluster Postgres service FQDN in all three chart overlays."
  type        = string
  default     = ""
}
