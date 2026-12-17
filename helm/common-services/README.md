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

The in-cluster image is the org pgvector build, set in `global-images.yaml` under `postgresql`. It needs `allowInsecureImages` because the Bitnami chart refuses a non-Bitnami image otherwise.

### Passwords (`global.secrets`)

Set in `secrets.yaml`. Empty values are filled by `bash generate_secrets.sh`, which never replaces a value that is already set.

| Key | What it is |
|---|---|
| `global.secrets.postgres.adminPassword` | Postgres admin. Must not be empty, or the Secrets and the bootstrap Job are skipped. |
| `global.secrets.postgres.signalsPassword`, `.aggregatorPassword`, `.keycloakPassword`, `.notificationPassword` | One login per database. |
| `global.secrets.postgres.aggregatorExportRoPassword`, `.campaignManagerSignalsRoPassword` | Read-only logins used by `platform-sync`. |
| `global.secrets.redis.password` | Redis password. |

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

### Cluster Autoscaler (`clusterAutoscaler`)

Off by default (`clusterAutoscaler.enabled: false`). To turn it on, set `clusterAutoscaler.enabled`, `clusterAutoscaler.clusterName`, `clusterAutoscaler.awsRegion` (default `ap-south-1`) and the IAM role in `clusterAutoscaler.serviceAccount.roleArn`.

### Kubernetes feature fields

Fields that need a recent Kubernetes render only when the cluster is at the version shown. Set a value to its "off" form in `common-services-overrides.yaml` to remove the field.

| Key | What it is | Default | Off |
|---|---|---|---|
| `rdsRelay.shutdown.preStopSleepSeconds` | preStop sleep on the socat container (1.34 and later). | `10` | `0` |
| `rdsRelay.shutdown.terminationGracePeriodSeconds` | Pod grace period, rendered only when the sleep is above `0`. Keep it above the sleep. | `40` | — |
| `rdsRelay.resizePolicy` | In-place resize policy on the socat container (1.35 and later). | CPU `NotRequired`, memory `RestartContainer` | `[]` |
| `clusterAutoscaler.podSecurityContext.seccompProfile` | Pod seccomp profile. | `{type: RuntimeDefault}` | `null` |
| `clusterAutoscaler.shutdown.preStopSleepSeconds`, `.terminationGracePeriodSeconds` | As for `rdsRelay`. | `0` (no hook), `40` | `0` |
| `clusterAutoscaler.resizePolicy` | As for `rdsRelay`. | CPU `NotRequired`, memory `RestartContainer` | `[]` |
| `jobs.podReplacementPolicy` | On the postgres-bootstrap and pg-ensure-extensions hook Jobs (1.34 and later): a new pod starts only after the old one has stopped. | `Failed` | `""` |
| `jobs.podFailurePolicy.enabled` | On the same Jobs: an eviction does not count against the retry limit. Rendered only while `jobs.podReplacementPolicy` is `Failed`. | `true` | `false` |

The rds-relay pod already sets `seccompProfile: RuntimeDefault` in its template; that has no value. A map value is turned off with `null`, not `{}`: Helm merges `{}` into the default and keeps it.

## Uninstall

```bash
bash deploy_services.sh destroy_common_services
```

This uninstalls the release and deletes the `common-services` namespace, which destroys the Postgres and Redis volumes. Back up first. It then removes the cert-manager CRDs, webhooks and the ACME account key, which survive `helm uninstall` and would break the next install. The `keycloak` release shares this namespace, so remove it first with `destroy_keycloak`.
