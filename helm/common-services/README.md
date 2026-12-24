# common-services

Umbrella Helm chart (chart name `platform`) for the shared, cluster-wide stack: Kong ingress, cert-manager with the `letsencrypt-prod` ClusterIssuer, Postgres, Redis and metrics-server. Install it once per cluster, before any app chart. Signals, the aggregator and Keycloak attach to the ingress class, issuer, Postgres and Redis it owns.

Release `common-services`, namespace `common-services`, deployed with `deploy_common_services`.

| Component | Purpose | Key |
|---|---|---|
| Kong (DB-less) | Ingress controller and default `IngressClass kong`. Rate limits are `KongClusterPlugin` tiers backed by Redis. | `kong` |
| cert-manager | Issues TLS certificates. The `letsencrypt-prod` ClusterIssuer is a template in this chart. | `cert-manager`, `issuer` |
| Postgres | Shared databases `aggregator`, `dpg`, `keycloak`, `notification`. In-cluster subchart, or a managed server. | `postgresql`, `postgresBootstrap` |
| Redis | Rate-limit counters and OTP state. | `redis` |
| metrics-server | Resource metrics for HPA and `kubectl top`. | `metrics-server` |
| Cluster Autoscaler | Scales the node group. Off by default. | `clusterAutoscaler` |

`ingress-nginx` is vendored but disabled (`ingress-nginx.enabled: false`). Kong is the only controller.

## Before you configure

- `kubectl` pointed at the target cluster and `helm` 3.13 or newer.
- An instance folder `deploy/<name>-cluster/` copied from `deploy/template/`, with `common-services-overrides.yaml` in it. The deploy script refuses to run without it.
- `secrets.yaml` filled in by `bash generate_secrets.sh`. The chart builds the `data-postgres` and `data-redis` Secrets from it.
- `cloud-values.yaml` written by `bash provision_infra.sh aws`, or filled by hand if the infra already exists.
- A default StorageClass in the cluster. Postgres and Redis volumes bind to it. `provision_infra.sh <cloud> default_sc` sets it; `deploy_common_services` does not.

## How to configure

Defaults live in `values.yaml`. Do not edit it. Set values in the instance files, then deploy from inside `deploy/`:

```bash
cd deploy
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_common_services
```

The script first applies the Kong and prometheus-operator CRDs server-side (Helm skips subchart CRDs), then runs `helm upgrade --install common-services` into the `common-services` namespace with `--wait --timeout 5m`. Files are layered in this order, later wins:

1. `helm/common-services/values.yaml`
2. `global-resources.yaml`
3. `global-images.yaml`
4. `global-values.yaml`
5. `common-services-overrides.yaml`
6. `cloud-values.yaml`
7. `secrets.yaml`

Check that it came up before deploying the app charts:

```bash
kubectl -n common-services get pods,pvc
kubectl get clusterissuer letsencrypt-prod
kubectl -n common-services get svc common-services-kong-proxy
```

The ClusterIssuer must be `READY=True`. Point your DNS records at the `common-services-kong-proxy` load balancer.

If certificates stay `READY=False`, run `bash deploy_services.sh fix_acme_issuer_uri`. It patches a blank `status.acme.uri` on the issuer and clears stuck certificate chains.

## Values to fill in

### Postgres (`postgresql`, `postgres`, `postgresBootstrap`)

| Key | What it is | Default | Set in |
|---|---|---|---|
| `postgresql.enabled` | Run Postgres inside the cluster. Set `false` when you use a managed database. | `true`; the template overrides set `false` | `common-services-overrides.yaml` |
| `global.cloud.postgres.host` | Managed Postgres host. Leave it out for in-cluster Postgres. | not set | `cloud-values.yaml` |
| `postgresBootstrap.databases` | Databases and owners the bootstrap Job creates, with their extensions. | `aggregator`, `dpg`, `keycloak`, `notification` | leave as is |
| `postgresql.primary.persistence.size` | Volume size of in-cluster Postgres. | `8Gi` | `common-services-overrides.yaml` |
| `rdsRelay.enabled` | A relay pod so you can port-forward to a private managed Postgres. | `false` | `common-services-overrides.yaml` |

The bootstrap Job runs as a post-install hook. It creates the databases and roles, including the read-only roles `campaign_manager_signals_ro` and `aggregator_export_ro` that Campaign Manager's `platform-sync` reads with. It runs when `global.cloud.postgres.host` is set or `postgresql.enabled` is true, and needs the admin password.

Re-run `deploy_common_services` after Signals and the aggregator are deployed, so the read-only grants land on their tables.

#### Moving the exports to the new organisation and coordinator ids

`platform-sync` and `s3-export` read `users.onboarded_by_coordinator_id`, `item_actions.performed_by_coordinator_id` and the tables `org_id_rollover_rows` and `org_id_rollover_coordinators` in the Signals database. The columns come with a Signals migration and the tables with the conversion (`signals-org-coordinator-ids` in adhoc-scripts). The bootstrap Job skips the grants for whatever does not exist yet, so it has to run again after the conversion. Run the conversion on every instance, also one with no old organisations, because both exports need the tables.

1. Pause both exports and let a running job finish. The two charts may be in different namespaces, and `s3-export` makes one CronJob per instance, so list them first and repeat the patch for each one:

   ```bash
   kubectl get cronjobs -A | grep -E 'platform-sync|s3-export'
   kubectl -n <namespace> patch cronjob <name> -p '{"spec":{"suspend":true}}'
   ```

2. Run the conversion, after its own preconditions: APIs and workers stopped, migrations run, snapshot taken. Follow the [Run section of its README](https://github.com/Blue-Dots-Economy/adhoc-scripts/blob/main/signals-org-coordinator-ids/README.md#run).
3. Run `deploy_common_services`.
4. Deploy the new exports: the new image tags with `deploy_campaign_manager` and `deploy_s3_exporter`.
5. Resume. The deploy may already have set `suspend` back to the value in your instance files. Check with the `get` command above, and for each CronJob that is still suspended and should run:

   ```bash
   kubectl -n <namespace> patch cronjob <name> -p '{"spec":{"suspend":false}}'
   ```

The in-cluster image is the org pgvector build, set in `global-images.yaml` under `postgresql`. It needs `allowInsecureImages` because the Bitnami chart refuses a non-Bitnami image otherwise.

### Passwords (`global.secrets`)

Set in `secrets.yaml`. Empty values are filled by `bash generate_secrets.sh`, which never replaces a value that is already set.

| Key | What it is |
|---|---|
| `global.secrets.postgres.adminPassword` | Postgres admin. Must not be empty, or the Secrets and the bootstrap Job are skipped. |
| `global.secrets.postgres.signalsPassword`, `.aggregatorPassword`, `.keycloakPassword`, `.notificationPassword` | One login per database. |
| `global.secrets.postgres.aggregatorExportRoPassword`, `.campaignManagerSignalsRoPassword` | Read-only logins used by `platform-sync`. |
| `global.secrets.redis.password` | Redis password. |
| `credentials.minioRootPassword` | MinIO root password. Only consumed when `minio.enabled` is true. |
| `credentials.minioAppSecretKey` | Secret key for MinIO's non-root app user. Hand-set, not generated — must equal `global.secrets.aws.secretAccessKey`. |

The Keycloak password must be the same value the `keycloak` release reads. It is one key in `secrets.yaml`, so leave it to the script.

### Ingress and certificates (`kong`, `issuer`)

| Key | What it is | Default | Set in |
|---|---|---|---|
| `issuer.acmeEmail` | Let's Encrypt registration email. Set your own. | `ops@sanketika.in` | `common-services-overrides.yaml` |
| `issuer.server` | ACME directory. Use the staging URL while debugging to avoid rate limits. | production | `common-services-overrides.yaml` |
| `kong.replicaCount` | Kong replicas. | `2` | `global-resources.yaml` |
| `kong.rateLimitTiers` | Per-minute limits for `rl-agg-web`, `rl-agg-api`, `rl-agg-auth`, `rl-signals-api`, `rl-signals-ui`, `rl-monitoring`. | see `values.yaml` | `common-services-overrides.yaml` |
| `kong.correlationId.enabled` | Stamps `X-Request-Id` on every request. | `true` | leave as is |

Three Kong settings go together: `kong.env.real_ip_header: proxy_protocol`, the proxy `proxy_protocol` parameters, and the `aws-load-balancer-proxy-protocol` service annotation. Change all three or none. A mismatch with the load balancer breaks all traffic. `kong.env.trusted_ips` must be the VPC CIDR, not `0.0.0.0/0`.

App charts reference this chart by name: `ingressClassName: kong`, the `cert-manager.io/cluster-issuer: letsencrypt-prod` annotation, `konghq.com/plugins` for a rate-limit tier, Postgres at `common-services-postgresql.common-services.svc` (or the managed host), Redis at `common-services-redis-master.common-services.svc`.

### Redis (`redis`)

`redis.commonConfiguration` is pinned to `maxmemory-policy noeviction` with `maxmemory 512mb`, under the 512Mi container limit. Do not switch it to `allkeys-lru`. Evicting keys would silently drop rate-limit counters and OTP state.

### MinIO (`minio`)

Off by default (`minio.enabled: false`) — AWS deployments use real S3, provisioned by the opentofu `storage` module and reached with IRSA. Turn it on only where there is no managed object store; point the aggregator and `s3-export` at it with `global.s3.endpoint`/`publicEndpoint` in `cloud-values.yaml`, not inside this block. `minio.buckets`, `minio.policies` and `minio.users` must agree with `global.s3.bucket` and `global.secrets.aws.accessKeyId`/`secretAccessKey` — see the example in `common-services-overrides.yaml`.

### Cluster Autoscaler (`clusterAutoscaler`)

Off by default (`clusterAutoscaler.enabled: false`). To turn it on, set `clusterAutoscaler.enabled`, `clusterAutoscaler.clusterName`, `clusterAutoscaler.awsRegion` (default `ap-south-1`) and the IAM role in `clusterAutoscaler.serviceAccount.roleArn`.

## Uninstall

```bash
bash deploy_services.sh destroy_common_services
```

This uninstalls the release and deletes the `common-services` namespace, which destroys the Postgres and Redis volumes. Back up first. It then removes the cert-manager CRDs, webhooks and the ACME account key, which survive `helm uninstall` and would break the next install. The `keycloak` release shares this namespace, so remove it first with `destroy_keycloak`.
