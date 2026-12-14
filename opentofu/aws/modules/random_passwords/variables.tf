# Lengths below are in BYTES for random_id (hex output = 2 * byte_length chars).
# i.e. `openssl rand -hex 16` ≡ byte_length = 16 → 32 hex chars.

# -----------------------------------------------------------------------------
# Common-services (shared postgres + redis StatefulSets) secrets
# -----------------------------------------------------------------------------
variable "postgres_admin_password_bytes" {
  type    = number
  default = 16
}

# -----------------------------------------------------------------------------
# Signals chart secrets
# -----------------------------------------------------------------------------
variable "signals_postgres_password_bytes" {
  type    = number
  default = 16
}

variable "campaign_manager_signals_ro_password_bytes" {
  type    = number
  default = 16
}

variable "aggregator_export_ro_password_bytes" {
  type    = number
  default = 16
}

# Campaign Manager's own app database (write role) + app secrets.
variable "campaign_manager_app_password_bytes" {
  type    = number
  default = 16
}

variable "campaign_manager_session_secret_bytes" {
  type    = number
  default = 32
}

variable "campaign_manager_cron_secret_bytes" {
  type    = number
  default = 32
}

variable "signals_redis_password_bytes" {
  type    = number
  default = 16
}

variable "signals_auth_secret_bytes" {
  type    = number
  default = 32
}

variable "signals_pii_key_bytes" {
  type    = number
  default = 32
}

variable "signals_notification_secret_bytes" {
  type    = number
  default = 32
}

variable "signals_instance_shared_secret_bytes" {
  type    = number
  default = 32
}

# -----------------------------------------------------------------------------
# Aggregator chart secrets
# -----------------------------------------------------------------------------
variable "aggregator_postgres_password_bytes" {
  type    = number
  default = 16
}

variable "aggregator_kc_bootstrap_admin_password_bytes" {
  type    = number
  default = 16
}

variable "aggregator_keycloak_admin_client_secret_bytes" {
  type    = number
  default = 32
}

variable "keycloak_postgres_password_bytes" {
  type    = number
  default = 24
}

variable "registry_postgres_password_bytes" {
  type    = number
  default = 24
}

variable "signals_api_client_secret_bytes" {
  type    = number
  default = 32
}

variable "signalstack_client_secret_bytes" {
  type    = number
  default = 32
}

variable "voice_dpg_signals_secret_bytes" {
  type    = number
  default = 32
}

variable "signals_search_client_secret_bytes" {
  type    = number
  default = 32
}

variable "campaign_manager_secret_bytes" {
  type    = number
  default = 32
}

variable "aggregator_approval_token_secret_bytes" {
  type    = number
  default = 32
}

variable "aggregator_session_key_bytes" {
  type    = number
  default = 32
}

variable "aggregator_oidc_client_secret_bytes" {
  type    = number
  default = 32
}

variable "sms_http_secret_bytes" {
  type    = number
  default = 32
}

# -----------------------------------------------------------------------------
# Monitoring chart secrets
# -----------------------------------------------------------------------------
variable "monitoring_grafana_password_length" {
  type        = number
  description = "Length of the generated Grafana admin password"
  default     = 16
}

# -----------------------------------------------------------------------------
# Shared / application-layer secrets
# -----------------------------------------------------------------------------
variable "encryption_string_length" {
  type        = number
  description = "Length of the generated encryption string (must be 32)"
  default     = 32
  validation {
    condition     = var.encryption_string_length == 32
    error_message = "encryption_string_length must be exactly 32."
  }
}

variable "random_string_length" {
  type        = number
  description = "Length of the generated app random/secret string (12–24)"
  default     = 24
  validation {
    condition     = var.random_string_length >= 12 && var.random_string_length <= 24
    error_message = "random_string_length must be between 12 and 24."
  }
}

variable "signalstack_admin_key_length" {
  type        = number
  description = "Length of the shared signals-DPG admin api key (aggregator.signalstackAdminKey == signals AGGREGATOR_DPG_API_KEY). Must be >= 32."
  default     = 48
  validation {
    condition     = var.signalstack_admin_key_length >= 32
    error_message = "signalstack_admin_key_length must be at least 32."
  }
}

variable "signals_search_api_key_length" {
  type        = number
  description = "Length of the signals api → signals-search /v1/relevance api key (signals SIGNALS_SEARCH_API_KEY). Must be >= 32; provision_service_users.sql rejects anything shorter."
  default     = 48
  validation {
    condition     = var.signals_search_api_key_length >= 32
    error_message = "signals_search_api_key_length must be at least 32."
  }
}

variable "raya_voice_bot_api_key_length" {
  type        = number
  description = "Length of the raya voice bot → signals api key (signals RAYA_VOICE_BOT_API_KEY). Must be >= 32; provision_service_users.sql rejects anything shorter."
  default     = 48
  validation {
    condition     = var.raya_voice_bot_api_key_length >= 32
    error_message = "raya_voice_bot_api_key_length must be at least 32."
  }
}

variable "exchange_adapter_api_key_length" {
  type        = number
  description = "Length of the exchange adapter → signals-search api key (signals EXCHANGE_ADAPTER_API_KEY). Must be >= 32; provision_service_users.sql rejects anything shorter."
  default     = 48
  validation {
    condition     = var.exchange_adapter_api_key_length >= 32
    error_message = "exchange_adapter_api_key_length must be at least 32."
  }
}
