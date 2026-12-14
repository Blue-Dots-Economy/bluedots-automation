# ─── Common-services postgres admin ─────────────────────────────────────────
resource "random_id" "postgres_admin_password" {
  byte_length = var.postgres_admin_password_bytes
}

# ─── Signals chart secrets ──────────────────────────────────────────────────
# All hex output via random_id.hex (length = 2 * byte_length).
resource "random_id" "signals_postgres_password" {
  byte_length = var.signals_postgres_password_bytes
}

# Read-only Signals role for Campaign Manager platform-sync.
resource "random_id" "campaign_manager_signals_ro_password" {
  byte_length = var.campaign_manager_signals_ro_password_bytes
}

# Read-only aggregator role for Campaign Manager platform-sync.
resource "random_id" "aggregator_export_ro_password" {
  byte_length = var.aggregator_export_ro_password_bytes
}

# Campaign Manager's own app database (write role) + app secrets.
resource "random_id" "campaign_manager_app_password" {
  byte_length = var.campaign_manager_app_password_bytes
}

resource "random_id" "campaign_manager_session_secret" {
  byte_length = var.campaign_manager_session_secret_bytes
}

resource "random_id" "campaign_manager_cron_secret" {
  byte_length = var.campaign_manager_cron_secret_bytes
}

resource "random_id" "signals_redis_password" {
  byte_length = var.signals_redis_password_bytes
}

resource "random_id" "signals_auth_secret" {
  byte_length = var.signals_auth_secret_bytes
}

# PII encryption key — base64 of 32 random bytes (equivalent to
# `openssl rand -base64 32`); exposed via the .b64_std output.
resource "random_id" "signals_pii_key" {
  byte_length = var.signals_pii_key_bytes
}

resource "random_id" "signals_notification_secret" {
  byte_length = var.signals_notification_secret_bytes
}

# Inter-instance peer-auth HMAC secret (INSTANCE_SHARED_SECRET). Min 32 chars;
# byte_length 32 → 64 hex chars. See signals-dpg#255.
resource "random_id" "signals_instance_shared_secret" {
  byte_length = var.signals_instance_shared_secret_bytes
}

# ─── Aggregator chart secrets ───────────────────────────────────────────────
resource "random_id" "aggregator_postgres_password" {
  byte_length = var.aggregator_postgres_password_bytes
}

resource "random_id" "aggregator_kc_bootstrap_admin_password" {
  byte_length = var.aggregator_kc_bootstrap_admin_password_bytes
}

resource "random_id" "aggregator_keycloak_admin_client_secret" {
  byte_length = var.aggregator_keycloak_admin_client_secret_bytes
}

# ── Shared Keycloak (helm/keycloak release) ──────────────────────────────────
# Postgres login for Keycloak's own `keycloak` DB role. Feeds BOTH
# credentials.keycloakPassword (common-services creates/syncs the role) AND
# secrets.keycloakPostgresPassword (Keycloak logs in) — one value, two consumers.
resource "random_id" "keycloak_postgres_password" {
  byte_length = var.keycloak_postgres_password_bytes
}

# ── Exchange registry (helm/exchange) ────────────────────────────────────────
# Postgres login for the Sunbird RC registry's `registry` DB role. Feeds BOTH
# credentials.registryPassword (common-services creates/syncs the role) AND
# secrets.exchangeRegistryPostgresPassword (the registry logs in).
resource "random_id" "registry_postgres_password" {
  byte_length = var.registry_postgres_password_bytes
}

# `signals-api` confidential client. Feeds the realm render in the keycloak
# release AND signals' KEYCLOAK_API_CLIENT_SECRET — must be one value.
resource "random_id" "signals_api_client_secret" {
  byte_length = var.signals_api_client_secret_bytes
}

# `aggregator-dpg` service client (Phase C service auth). Required even while
# unused: the client exists in the shared realm and render-realm.sh refuses an
# empty client secret.
resource "random_id" "signalstack_client_secret" {
  byte_length = var.signalstack_client_secret_bytes
}

# `voice-dpg` service client. Same reasoning as above.
resource "random_id" "voice_dpg_signals_secret" {
  byte_length = var.voice_dpg_signals_secret_bytes
}

# `campaign-manager` client. Confidential client for the external campaign
# manager: coordinators take password-grant tokens on it for the org-scoped
# campaign routes.
resource "random_id" "campaign_manager_secret" {
  byte_length = var.campaign_manager_secret_bytes
}

# `signals-search-client` client. signals-search obtains client-credentials
# tokens with it to call the Signals-DPG geocode endpoint. The same value must
# reach the keycloak release (secrets.signalsSearchClientSecret) and the search
# subchart (KEYCLOAK_CLIENT_SECRET).
resource "random_id" "signals_search_client_secret" {
  byte_length = var.signals_search_client_secret_bytes
}

resource "random_id" "aggregator_approval_token_secret" {
  byte_length = var.aggregator_approval_token_secret_bytes
}

resource "random_id" "aggregator_session_key" {
  byte_length = var.aggregator_session_key_bytes
}

resource "random_id" "aggregator_oidc_client_secret" {
  byte_length = var.aggregator_oidc_client_secret_bytes
}

# Keycloak -> notification-service OTP signing key (keycloak.smsProvider: http).
resource "random_id" "sms_http_secret" {
  byte_length = var.sms_http_secret_bytes
}

# ─── Monitoring chart secrets ───────────────────────────────────────────────
resource "random_password" "monitoring_grafana_password" {
  length  = var.monitoring_grafana_password_length
  special = false
}

# ─── Shared application-layer secrets ───────────────────────────────────────
# 32-char encryption key used by application-layer field encryption.
resource "random_password" "encryption_string" {
  length  = var.encryption_string_length
  special = false
}

# 12–24 char shared random string used as a salt / token seed by the application.
resource "random_password" "random_string" {
  length  = var.random_string_length
  special = false
}

# Shared raw API key consumed by BOTH:
#   - aggregator helm chart: secrets.signalstackAdminKey
#   - signals helm chart:    api.apiconfig.data.AGGREGATOR_DPG_API_KEY
resource "random_password" "signalstack_admin_key" {
  length  = var.signalstack_admin_key_length
  special = false
}

# Raw api key the signals api sends to signals-search POST /v1/relevance as
# x-api-key (backs match-score since signals-dpg#352 retired dpg_scoring).
# Same shape as signalstack_admin_key above and seeded the same way: the api
# migrate-job hashes it into the signals `apikey` table via
# provision_service_users.sql, so only the hash reaches the callee. A distinct
# key (not a reuse of signalstack_admin_key) keeps the two callers separately
# rotatable and separately rate-limitable.
resource "random_password" "signals_search_api_key" {
  length  = var.signals_search_api_key_length
  special = false
}

# Raw api key the raya voice bot sends to the signals api as x-api-key. Same
# shape and seeding path as signalstack_admin_key above: the api migrate-job
# hashes it into the signals `apikey` table via provision_service_users.sql,
# so only the hash reaches signals. Distinct from voice_dpg_signals_secret (the
# `voice-dpg` Keycloak client-credentials secret) — that authenticates the same
# bot over OIDC, this one over the api-key path, and the two rotate separately.
resource "random_password" "raya_voice_bot_api_key" {
  length  = var.raya_voice_bot_api_key_length
  special = false
}

# Raw api key the exchange adapter sends to signals-search (sync answer,
# publish, purge) as x-api-key, as the `exchange-adapter` service user. Same
# seeding path as the keys above (provision_service_users.sql).
resource "random_password" "exchange_adapter_api_key" {
  length  = var.exchange_adapter_api_key_length
  special = false
}
