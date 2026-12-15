# bluedots-automation

Infrastructure and deployment tooling for the Blue Dots Economy platform. It provisions an AWS EKS cluster and its supporting resources with OpenTofu and Terragrunt, then deploys the application stack onto it with Helm. One instance is one folder under `deploy/`; the same scripts serve every instance.

Step-by-step guide: [DEPLOYMENT.md](DEPLOYMENT.md). Configuration references: [docs/infra-reference.md](docs/infra-reference.md) (`infra.yaml`) and [docs/services-reference.md](docs/services-reference.md) (`global-values.yaml` and the overrides files).

## Repository layout

```
deploy/
  provision_infra.sh      infra: plan, apply, destroy (OpenTofu + Terragrunt)
  deploy_services.sh      helm releases: deploy_*, lint, preflight, cleanup_all_services
  generate_secrets.sh     fills secrets.yaml with generated passwords
  template/               starting copy of an instance folder
  <name>-cluster/         one instance (git-ignored), copied from template/
infra/aws/                OpenTofu and Terragrunt code: _common/, modules/, units/, scripts/
helm/                     one chart per release (table below)
dockerfiles/              base images built here: keycloak/, opa-envoy/, postgres/
scripts/                  helper and test scripts (realm build, schema fetch, asserts)
docs/                     reference docs and runbooks
.github/                  workflows, composite actions, image mirror lists
DEPLOYMENT.md            the deployment guide
```

## Charts, releases and namespaces

| Directory | Chart name | Release | Namespace | Deploy function |
|---|---|---|---|---|
| [helm/monitoring](helm/monitoring/README.md) | `monitoring` | `monitoring` | `monitoring` | `deploy_monitoring` |
| [helm/common-services](helm/common-services/README.md) | `platform` | `common-services` | `common-services` | `deploy_common_services` |
| [helm/keycloak](helm/keycloak/README.md) | `keycloak-platform` | `keycloak` | `common-services` | `deploy_keycloak` |
| [helm/notification-service](helm/notification-service/README.md) | `notification-service` | `notification-service` | `bd-notifications` | `deploy_notification_service` |
| [helm/signals](helm/signals/README.md) | `dpg` | `signals` | `signals` | `deploy_signals` |
| [helm/search](helm/search/README.md) | `search` | `search` | `bd-discover` | `deploy_search` |
| [helm/aggregator](helm/aggregator/README.md) | `aggregator-dpg` | `aggregator` | `aggregator` | `deploy_aggregator` |
| [helm/campaign-manager](helm/campaign-manager/README.md) | `campaign-manager` | `campaign-manager` | `campaign-manager` | `deploy_campaign_manager` |
| [helm/s3-export](helm/s3-export/README.md) | `s3-export` | `s3-export` | `s3-export` | `deploy_s3_exporter` |

The directory, chart name, release and namespace differ in places: `helm list` showing `dpg` means Signals, and Keycloak is its own release in the `common-services` namespace. `deploy_all_services` runs, in this order: monitoring, common-services, keycloak, notification-service, signals, search, aggregator, campaign-manager. `s3-export` is deployed on its own. See [helm/README.md](helm/README.md) for how the values files layer.

## Quick start

Run from inside `deploy/`. The full procedure, including the checks between steps, is in [DEPLOYMENT.md](DEPLOYMENT.md).

```bash
cd deploy
cp -r template my-dev-cluster && export INSTANCE_DIR=my-dev-cluster   # edit infra.yaml and global-values.yaml
bash generate_secrets.sh                                              # fill secrets.yaml
bash provision_infra.sh aws apply                                     # cluster, network, IAM, storage; writes cloud-values.yaml
bash provision_infra.sh aws grant_admin                               # cluster-admin for your IAM role
aws eks update-kubeconfig --name <name>-<environment>-cluster --region <region>
bash provision_infra.sh aws default_sc                                # default StorageClass
bash deploy_services.sh preflight                                     # tools, cluster, secrets in place
bash deploy_services.sh deploy_all_services                           # every release in order
bash deploy_services.sh cleanup_all_services                          # tear the services down
```

Parts of the infra can be run alone: `bash provision_infra.sh aws <part> plan|apply|destroy`, where a part is a folder under `infra/aws/units/`. Individual releases are deployed with `bash deploy_services.sh deploy_<name>`.

## Branches

Work moves up a promotion chain: `<feature-branch>` to `feature` to `develop` to `main`. `main` is the canonical branch.

PRs into `develop` run the `develop-pr-gate` workflow (`.github/workflows/develop-pr-gate.yml`, composite action in `.github/actions/pr-gate/`). It fails unless the PR has a non-empty `## Release Notes` section (see the [PR template](.github/PULL_REQUEST_TEMPLATE.md)) and a change to `README.md` or `CLAUDE.md`. The `no-release-notes` and `no-doc-update` labels waive each condition.

## Images

App images are pinned per component in `global-images.yaml` of the instance. Three images are built from this repo by their workflows; pin the resulting `sha-xxxxxxx` tag in `global-images.yaml`:

| Workflow | Builds | Rebuild when |
|---|---|---|
| `build-postgres-image.yml` | `dockerfiles/postgres/` (`ghcr.io/blue-dots-economy/postgres-pgvector`) | pgvector or the Postgres base changes |
| `build-keycloak-image.yml` | `dockerfiles/keycloak/` (`ghcr.io/blue-dots-economy/keycloak-server`) | the OTP authenticator jar or the Keycloak minor changes |
| `build-opa-envoy-image.yml` | `dockerfiles/opa-envoy/` (`ghcr.io/blue-dots-economy/opa-envoy`, the aggregator api's OPA sidecar) | the OPA or opa-envoy plugin version changes |

The jar-bump procedure is in [dockerfiles/keycloak/providers/README.md](dockerfiles/keycloak/providers/README.md). Third-party images under `ghcr.io/blue-dots-economy/dhi/*` are Docker Hardened Images mirrored by `.github/workflows/mirror-dhi-images.yml`; the mirrored list is `.github/dhi-mirror-images.txt` and deliberate exceptions, with reasons, are in `.github/dhi-exempt-images.txt`. Private-image pull secrets are described in [docs/services-reference.md](docs/services-reference.md).

## Documentation

- [DEPLOYMENT.md](DEPLOYMENT.md): create the infra, deploy the services, troubleshoot.
- [docs/infra-reference.md](docs/infra-reference.md): every `infra.yaml` key.
- [docs/services-reference.md](docs/services-reference.md): `global-values.yaml`, overrides, images, secrets.
- Runbooks: [unified Keycloak migration](docs/unified-keycloak-migration-runbook.md), [user-id claim rollout](docs/user-id-claim-rollout-runbook.md), [aggregator RBAC and OPA plan](docs/aggregator-rbac-opa-plan.md).
- Chart READMEs: see the table above.
