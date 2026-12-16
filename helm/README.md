# Helm charts

One chart per release. They are installed by `deploy/deploy_services.sh`, which supplies the values files; see [DEPLOYMENT.md](../DEPLOYMENT.md) for the procedure.

| Chart | Chart name | Release | Namespace | What it deploys |
|---|---|---|---|---|
| [monitoring](monitoring/README.md) | `monitoring` | `monitoring` | `monitoring` | Prometheus, Alertmanager, Loki, Alloy, Jaeger, Grafana |
| [common-services](common-services/README.md) | `platform` | `common-services` | `common-services` | Kong ingress, cert-manager, shared Postgres and Redis, database bootstrap |
| [keycloak](keycloak/README.md) | `keycloak-platform` | `keycloak` | `common-services` | Shared Keycloak realm for both apps |
| [notification-service](notification-service/README.md) | `notification-service` | `notification-service` | `bd-notifications` | Email and SMS delivery |
| [signals](signals/README.md) | `dpg` | `signals` | `signals` | Signals api and ui |
| [search](search/README.md) | `search` | `search` | `bd-discover` | Search api |
| [aggregator](aggregator/README.md) | `aggregator-dpg` | `aggregator` | `aggregator` | Aggregator web, api, worker |
| [campaign-manager](campaign-manager/README.md) | `campaign-manager` | `campaign-manager` | `campaign-manager` | Campaign Manager app |
| [s3-export](s3-export/README.md) | `s3-export` | `s3-export` | `s3-export` | S3 exporter |
| [sunbird-rc](sunbird-rc/README.md) | `sunbird-rc` | `sunbird-rc` | `sunbird-rc` | Identity service and Vault for profile verification |

The directory, chart name, release and namespace are not always the same: `helm list` showing `dpg` means Signals. Release names and namespaces can be overridden with the `*_REL` and `*_NS` environment variables in `deploy_services.sh`.

## Order

`deploy_all_services` creates the namespaces and image pull secrets, then installs: monitoring, common-services, keycloak, notification-service, signals, search, aggregator, campaign-manager, sunbird-rc. `s3-export` is deployed on its own with `deploy_s3_exporter`.

## Values files

Chart `values.yaml` files hold defaults only. Each release is installed with `helm upgrade --install` and a stack of `-f` files from the instance folder (`$INSTANCE_DIR`); later files win:

| Order | File | Holds |
|---|---|---|
| 1 | `global-resources.yaml` | replicas, HPA, PDB, container resources (not used by monitoring or s3-export) |
| 2 | `global-images.yaml` | image repository, tag, pull policy and pull-secret settings (not used by monitoring) |
| 3 | `global-values.yaml` | non-secret config: hosts, network and brand, SMTP, app config |
| 4 | `<release>-overrides.yaml` | per-release overrides |
| 5 | `cloud-values.yaml` | cloud outputs written by `provision_infra.sh aws output-file apply` (not used by monitoring) |
| 6 | `secrets.yaml` | generated and hand-entered secrets (gitignored) |

`notification-service` also takes `pinnacle-templates.yaml` when present. `EXTRA_HELM_ARGS` is appended after every file on the app charts, for example to change one image tag for one run:

```bash
EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" bash deploy_services.sh deploy_signals
```

The keys in each file are documented in [docs/services-reference.md](../docs/services-reference.md).

## App configs

Network schemas, consent files and reference data for signals, notification-service, search and aggregator come from `$INSTANCE_DIR/app-configs/`, controlled by the `app_configs:` block in `global-values.yaml`. `bash deploy_services.sh fetch_app_configs` fetches them, and the deploy functions copy them into the charts' `files/` folders before installing.
