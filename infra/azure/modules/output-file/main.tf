locals {
  cloud_values_file = "${var.base_location}/cloud-values.yaml"
  managed_pg        = var.postgres_host != ""

  cloud_values = {
    "global.s3.region"                             = "" # empty so the chart's S3 defaults never apply
    "global.s3.bucket"                             = ""
    "global.cloud.iam.appRoleArn"                  = null # AWS only
    "global.database.host"                         = local.managed_pg ? var.postgres_host : "common-services-postgresql.common-services.svc.cluster.local"
    "global.cloud.postgres.host"                   = local.managed_pg ? var.postgres_host : null
    "global.cloud.postgres.adminUser"              = local.managed_pg ? var.postgres_admin_user : null
    "postgresBootstrap.grantPublicSchema"          = local.managed_pg # false, not null: removing the key leaves an empty postgresBootstrap block that hides the chart defaults
    "global.cloud.azure.workloadIdentity.clientId" = var.workload_identity_client_id
    "global.cloud.azure.storage.account"           = var.storage_account_name
    "global.cloud.azure.storage.container"         = var.storage_container
    "global.cloud.azure.storage.blobEndpoint"      = var.blob_endpoint
    "global.cloud.signals.publicHost"              = var.signals_public_hosts[0]
    "global.cloud.signals.hostBindings"            = var.signals_host_bindings
    "global.cloud.signals.allowedOrigins"          = var.signals_allowed_origins
    "global.cloud.signals.network"                 = var.signals_network

    # Azure LB has no PROXY protocol; Local policy keeps the client IP on the TCP connection.
    "kong.proxy.annotations"           = { "service.beta.kubernetes.io/aws-load-balancer-proxy-protocol" = null }
    "kong.proxy.externalTrafficPolicy" = "Local"
    "kong.proxy.http.parameters"       = []
    "kong.proxy.tls.parameters"        = ["http2"]
    "kong.env.real_ip_header"          = "X-Forwarded-For"
    "kong.env.trusted_ips"             = var.vnet_cidr
    "metrics-server.enabled"           = false # AKS ships its own
    "clusterAutoscaler.enabled"        = false # AKS runs the autoscaler for the node pool
  }
}

resource "terraform_data" "cloud_values" {
  triggers_replace = [sha256(jsonencode(local.cloud_values)), fileexists(local.cloud_values_file)]

  provisioner "local-exec" {
    command     = "python3 \"$SCRIPT\" \"$FILE\""
    environment = { SCRIPT = var.set_values_script, FILE = local.cloud_values_file, VALUES = jsonencode(local.cloud_values) }
  }
}
