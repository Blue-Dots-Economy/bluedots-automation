locals {
  values_dir = "${var.base_location}/.."

  # RDS endpoint when present, else the in-cluster Postgres service.
  signals_db_host = var.postgres_host != "" ? var.postgres_host : "common-services-postgresql.common-services.svc.cluster.local"

  # Read-only URLs platform-sync reads from.
  aggregator_export_database_url = format(
    "postgresql://aggregator_export_ro:%s@%s:5432/aggregator",
    var.aggregator_export_ro_password, local.signals_db_host,
  )
  campaign_manager_signals_database_url = format(
    "postgresql://campaign_manager_signals_ro:%s@%s:5432/dpg",
    var.campaign_manager_signals_ro_password, local.signals_db_host,
  )
}

# Renamed from global_credentials -> global_secrets (file renamed to
# global-secrets.yaml). Keeps existing state pointed at the same object
# instead of destroying/recreating it.
moved {
  from = local_sensitive_file.global_credentials
  to   = local_sensitive_file.global_secrets
}

# Single secrets file for all charts — secrets only at ROOT level.
# Each chart reads this same file; helm ignores keys it doesn't recognise.
resource "local_sensitive_file" "global_secrets" {
  filename        = "${local.values_dir}/global-secrets.yaml"
  file_permission = "0600"
  content = templatefile("${path.module}/global-secrets.yaml.tfpl", {
    postgres_admin_password                      = var.postgres_admin_password
    aggregator_postgres_password                 = var.aggregator_postgres_password
    signals_postgres_password                    = var.signals_postgres_password
    aggregator_export_ro_password                = var.aggregator_export_ro_password
    aggregator_export_database_url               = local.aggregator_export_database_url
    campaign_manager_signals_ro_password         = var.campaign_manager_signals_ro_password
    campaign_manager_signals_database_url        = local.campaign_manager_signals_database_url
    campaign_manager_app_password                = var.campaign_manager_app_password
    campaign_manager_session_secret              = var.campaign_manager_session_secret
    campaign_manager_cron_secret                 = var.campaign_manager_cron_secret
    campaign_manager_google_service_account_json = var.campaign_manager_google_service_account_json
    signals_redis_password                       = var.signals_redis_password
    monitoring_grafana_password                  = var.monitoring_grafana_password
    keycloak_postgres_password                   = var.keycloak_postgres_password
    notification_postgres_password               = var.notification_postgres_password
    identity_postgres_password                   = var.identity_postgres_password
    signals_api_client_secret                    = var.signals_api_client_secret
    signalstack_client_secret                    = var.signalstack_client_secret
    voice_dpg_signals_secret                     = var.voice_dpg_signals_secret
    campaign_manager_secret                      = var.campaign_manager_secret
    signals_search_client_secret                 = var.signals_search_client_secret
    aggregator_kc_bootstrap_admin_password       = var.aggregator_kc_bootstrap_admin_password
    aggregator_keycloak_admin_client_secret      = var.aggregator_keycloak_admin_client_secret
    aggregator_approval_token_secret             = var.aggregator_approval_token_secret
    aggregator_session_key                       = var.aggregator_session_key
    aggregator_oidc_client_secret                = var.aggregator_oidc_client_secret
    signalstack_admin_key                        = var.signalstack_admin_key
    signals_auth_secret                          = var.signals_auth_secret
    signals_pii_key                              = var.signals_pii_key
    signals_notification_secret                  = var.signals_notification_secret
    ns_admin_secret                              = var.ns_admin_secret
    signals_search_api_key                       = var.signals_search_api_key
    raya_voice_bot_api_key                       = var.raya_voice_bot_api_key
    signals_instance_shared_secret               = var.signals_instance_shared_secret
    smtp_user                                    = var.smtp_user

    # Hand-entered secrets from the env's gitignored secrets.yaml. Each is
    # templated into every chart that needs it, so copies can't drift.
    smtp_password     = var.smtp_password
    raya_api_key      = var.raya_api_key
    msg91_auth_key    = var.msg91_auth_key
    msg91_template_id = var.msg91_template_id

    pinnacle_api_key               = var.pinnacle_api_key
    pinnacle_sender_id             = var.pinnacle_sender_id
    pinnacle_dlt_entity_id         = var.pinnacle_dlt_entity_id
    pinnacle_login_otp_template_id = var.pinnacle_login_otp_template_id
    sms_login_otp_body             = var.sms_login_otp_body
    muzztech_api_key               = var.muzztech_api_key
    muzztech_sender_name           = var.muzztech_sender_name
    sms_http_secret                = var.sms_http_secret

    google_maps_api_key      = var.google_maps_api_key
    google_geocoding_api_key = var.google_geocoding_api_key

    aggregator_google_maps_api_key = var.aggregator_google_maps_api_key

    mappls_web_key   = var.mappls_web_key
    mappls_cloud_key = var.mappls_cloud_key

    discord_critical_webhook = var.discord_critical_webhook
    discord_warning_webhook  = var.discord_warning_webhook
    discord_info_webhook     = var.discord_info_webhook
  })
}

# OpenTofu-generated non-secret values — cloud infra outputs (S3, IRSA) plus
# values computed from user inputs that plain YAML anchors can't express
# (list indexing, string join, path concatenation).
resource "local_sensitive_file" "global_cloud_values" {
  filename        = "${local.values_dir}/global-cloud-values.yaml"
  file_permission = "0600"
  content = templatefile("${path.module}/global-cloud-values.yaml.tfpl", {
    cloud_storage_region     = var.cloud_storage_region
    storage_bucket_public    = var.storage_bucket_public
    app_sa_role_arn          = var.app_sa_role_arn
    signals_public_hosts     = var.signals_public_hosts
    signals_allowed_origins  = var.signals_allowed_origins
    signals_network          = var.signals_network
    signals_host_bindings    = var.signals_host_bindings
    postgres_host            = var.postgres_host
    campaign_manager_db_host = local.signals_db_host
    identity_db_host         = local.signals_db_host
  })
}
