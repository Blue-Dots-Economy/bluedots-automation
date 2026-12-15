locals {
  global_vars          = yamldecode(file("${get_env("INSTANCE_DIR")}/global-values.yaml"))
  infra                = yamldecode(file("${get_env("INSTANCE_DIR")}/infra.yaml"))
  cloud_storage_region = local.infra.region
  db_enabled           = try(local.infra.database.enabled, true)

  # ── Signals hosts (host-routed served binding) ─────────────────────────────
  # signals_public_hosts is the SOLE source of the served hostnames (UI + /api).
  # List one host for a single domain, several for multi-domain — no legacy
  # single-host fallback. host_bindings maps each host to "<network>/<domain>".
  signals_public_hosts  = local.global_vars.global.signals_public_hosts
  signals_host_bindings = try(local.global_vars.global.signals_host_bindings, "")
  # Network served by this deployment — shared by signals (NETWORK_CONFIG_LOCAL_FILE,
  # schema mount, VITE_NETWORK_NAME) AND aggregator (aggregatorNetwork).
  network = try(local.global_vars.global.network, "orange_dot")
  # CORS origins: localhost dev + https://<each served host>.
  signals_allowed_origins = join(",", concat(["http://localhost:8080", "http://127.0.0.1:8080"], [for h in local.signals_public_hosts : "https://${h}"]))
}

terraform {
  source = "../../modules//output-file/"
}

dependency "iam" {
  config_path                             = "../iam"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    app_sa_role_arn = "arn:aws:iam::123456789012:role/dummy-app-sa"
  }
}

dependency "storage" {
  config_path                             = "../storage"
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    storage_bucket_public = ""
    buckets               = {}
  }
}

dependency "rds" {
  config_path                             = "../rds"
  skip_outputs                            = !local.db_enabled # no RDS: cloud-values gets no managed Postgres host
  mock_outputs_merge_strategy_with_state  = "shallow"
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "destroy"]
  mock_outputs = {
    # RDS endpoint resolves to a real, reachable host instead of a dummy.
    db_address = "common-services-postgresql.common-services.svc.cluster.local"
  }
}

inputs = {
  base_location        = get_env("INSTANCE_DIR") # cloud-values.yaml is written here
  cloud_storage_region = local.cloud_storage_region

  # Signals computed config inputs
  signals_public_hosts    = local.signals_public_hosts
  signals_host_bindings   = local.signals_host_bindings
  signals_network         = local.network
  signals_allowed_origins = local.signals_allowed_origins

  # IAM — the aggregator api/worker's role.
  app_sa_role_arn = dependency.iam.outputs.app_sa_role_arn

  # Storage — the aggregator's public bucket.
  storage_bucket_public = dependency.storage.outputs.storage_bucket_public == null ? "" : dependency.storage.outputs.storage_bucket_public

  # RDS (managed Postgres) — endpoint hostname injected into all three chart overlays
  postgres_host = local.db_enabled ? dependency.rds.outputs.db_address : ""
}
