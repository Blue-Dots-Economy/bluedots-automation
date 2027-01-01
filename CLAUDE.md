# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

**bluedots-automation** is the infrastructure-as-code and deployment system for the Blue Dots Economy platform. It does two things:

1. **Provisions AWS EKS or Azure AKS infrastructure** using OpenTofu + Terragrunt (`infra/aws/`, `infra/azure/`), driven by `deploy/provision_infra.sh <aws|azure>`; the cloud must match `cloud:` in the instance's `infra.yaml` (`aws` when absent).
2. **Deploys the application stack** to Kubernetes using Helm (`helm/`), driven by `deploy/deploy_services.sh`.

Each deployment is an **instance folder** (`deploy/<name>-cluster/`, git-ignored) copied from `deploy/template/`. The scripts need `INSTANCE_DIR` exported and are run from inside `deploy/` as `bash <script> ...`. See [DEPLOYMENT.md](DEPLOYMENT.md) for the guide; [docs/infra-reference.md](docs/infra-reference.md) and [docs/services-reference.md](docs/services-reference.md) document the instance files; each chart under `helm/` has a README for its values.

> ⚠️ **There is no Makefile and no `install.sh`.** Older docs referenced `make install` and `install.sh`; both are gone. The three scripts in `deploy/` are the entrypoints. Treat any `make ...`, `install.sh` or `opentofu/aws/<env>` in stray comments as stale.

**Subsystem docs** (auto-load when you work in that tree; read before making changes there):
- **`infra/CLAUDE.md`**: Terragrunt unit structure, provision order, network topology, EKS placement and capacity, RDS wiring, private-cluster access, infra state.
- **`helm/CLAUDE.md`**: Kong ingress and CRD gotchas, cert-manager ACME workaround, actingOrgId step, consent and app-config delivery, chart structure, image pull secrets.
- **`.claude/rules/pr-gate.md`**: the develop-PR docs and release-notes gate (path-scoped to `.github/**`).

---

## Coding principles

Behavioural guidelines to reduce common LLM coding mistakes (from [andrej-karpathy-skills](https://github.com/multica-ai/andrej-karpathy-skills)). They bias toward caution over speed; for trivial tasks, use judgment.

### 1. Think before coding

**Don't assume. Don't hide confusion. Surface tradeoffs.**

Before implementing:

- State your assumptions explicitly. If uncertain, ask.
- If multiple interpretations exist, present them — don't pick silently.
- If a simpler approach exists, say so. Push back when warranted.
- If something is unclear, stop. Name what's confusing. Ask.

### 2. Simplicity first

**Minimum code that solves the problem. Nothing speculative.**

- No features beyond what was asked.
- No abstractions for single-use code.
- No "flexibility" or "configurability" that wasn't requested.
- No error handling for impossible scenarios.
- If you write 200 lines and it could be 50, rewrite it.

Ask yourself: "Would a senior engineer say this is overcomplicated?" If yes, simplify.

### 3. Surgical changes

**Touch only what you must. Clean up only your own mess.**

When editing existing code:

- Don't "improve" adjacent code, comments, or formatting.
- Don't refactor things that aren't broken.
- Match existing style, even if you'd do it differently.
- If you notice unrelated dead code, mention it — don't delete it.

When your changes create orphans:

- Remove imports/variables/functions that YOUR changes made unused.
- Don't remove pre-existing dead code unless asked.

The test: every changed line should trace directly to the user's request.

### 4. Goal-driven execution

**Define success criteria. Loop until verified.**

Transform tasks into verifiable goals:

- "Add validation" → "Write tests for invalid inputs, then make them pass"
- "Fix the bug" → "Write a test that reproduces it, then make it pass"
- "Refactor X" → "Ensure tests pass before and after"

For multi-step tasks, state a brief plan:

```
1. [Step] → verify: [check]
2. [Step] → verify: [check]
3. [Step] → verify: [check]
```

Strong success criteria let you loop independently. Weak criteria ("make it work") require constant clarification.

## Directory vs Chart vs Release vs Namespace

Release name matches the directory name. Namespace usually does too; the exceptions are `keycloak`, `notification-service` and `search` (see the table). The Helm **chart name** (`name:` in `Chart.yaml`) differs for the app charts: when `helm list`, logs or templates say **`dpg`**, that is the **Signals** chart in `helm/signals/`.

| Directory | Chart `name` | Release | Namespace | Purpose |
|---|---|---|---|---|
| `helm/monitoring/` | `monitoring` | `monitoring` | `monitoring` | Prometheus, Alertmanager, Loki, Alloy, Jaeger, Grafana |
| `helm/common-services/` | `platform` | `common-services` | `common-services` | Kong ingress, cert-manager, shared Postgres (org **portable-pgvector** image), Redis, metrics-server |
| `helm/keycloak/` | `keycloak-platform` | `keycloak` | **`common-services`** | Shared Keycloak: one realm holding both DPGs' clients. A common service, so it lives in the common-services namespace |
| `helm/notification-service/` | `notification-service` | `notification-service` | **`bd-notifications`** | Email and SMS delivery |
| `helm/signals/` | `dpg` | `signals` | `signals` | Signals api and ui |
| `helm/search/` | `search` | `search` | **`bd-discover`** | Search api, worker and embeddings |
| `helm/aggregator/` | `aggregator-dpg` | `aggregator` | `aggregator` | Aggregator portal (web/BFF, api, worker) |
| `helm/campaign-manager/` | `campaign-manager` | `campaign-manager` | `campaign-manager` | Campaign Manager (app, raya-sync, platform-sync); **off by default** (`global.enabled` in `campaign-manager-overrides.yaml`) |
| `helm/s3-export/` | `s3-export` | `s3-export` | `s3-export` | Scheduled export to S3; **off by default** |
| `helm/sunbird-rc/` | `sunbird-rc` | `sunbird-rc` | `sunbird-rc` | Sunbird RC identity service and Vault for profile verification; **off by default** (`sunbird-rc-overrides.yaml`) |
| `helm/external-secrets/` | `external-secrets` | `external-secrets` | `external-secrets` | External Secrets Operator for the exchange layer; **off unless `_exchange_enabled`** |
| `helm/openbao/` | `openbao` | `openbao` | `openbao` | OpenBao, the store for the exchange's signing keys; **off unless `_exchange_enabled`** |
| `helm/exchange/` | `exchange` | `exchange` | `exchange` | Exchange adapter, its Sunbird RC registry and the public front door; **off unless `_exchange_enabled`** (see `helm/exchange/README.md`) |

Namespaces, release names and file paths are overridable with environment variables (`CS_NS`, `NOTIF_NS`, `SEARCH_NS`, `CS_REL`, `GLOBAL_VALUES`, ...); the full list is at the top of `deploy/deploy_services.sh` and in [DEPLOYMENT.md](DEPLOYMENT.md#overridable-variables).

---

## Deploy Order (STRICT)

`deploy_all_services` runs `preflight`, creates the namespaces and the image pull secret, then deploys in this order; **common-services → keycloak → notification-service → signals → search → aggregator** is mandatory:

1. **`monitoring`**: first so metrics and alerts are live from the start (its `kube-prometheus-stack` ships the ServiceMonitor/PodMonitor/PrometheusRule CRDs). Optional: `deploy_common_services` and `deploy_notification_service` apply those CRDs themselves, so skipping monitoring still works.
2. **`common-services`**: owns the Kong ingress controller, cert-manager and the `letsencrypt-prod` ClusterIssuer, and shared Postgres/Redis. Without it, other Ingresses sit Pending and ACME challenges fail.
3. **`keycloak`**: the shared realm for both DPGs. **Must be its own release, not a subchart of `common-services`.** The `keycloak` database is created by common-services' `postgres-bootstrap-job`, a **post-install hook**; Helm with `--wait` waits for main resources to be Ready *before* running post-install hooks, so a Keycloak Deployment inside that release would crash-loop on the missing database while the hook that creates it never runs, and the release deadlocks. Do not "simplify" this back in.
4. **`notification-service`**: needs its own `notification` database (created by the common-services bootstrap job) and Keycloak for bearer auth.
5. **`signals`**: connects to the shared databases in `common-services`. Its api asserts Keycloak config at boot (`AUTH_PROVIDER=keycloak` is the only supported value), hence keycloak first.
6. **`search`**: calls Signals and Keycloak.
7. **exchange layer** (`external-secrets`, `openbao`, `exchange`): only when `_exchange_enabled` is true, via `deploy_exchange_layer`. After search, because the adapter syncs into it; the registry's database comes from the common-services bootstrap Job. OpenBao's first bring-up needs a human (see `helm/CLAUDE.md`).
8. **`aggregator`**: same shared databases; needs the `actingOrgId` manual step after signals (see `helm/CLAUDE.md`).
9. **`campaign-manager`**: renders nothing unless enabled.
10. **`sunbird-rc`**: renders nothing unless enabled; never deletes its namespace, which holds Vault's unseal keys.

`s3-export` is not in `deploy_all_services`; deploy it with `deploy_s3_exporter`. Each `deploy_*` runs `helm upgrade --install ... --wait`, so it blocks on its own pods but does **not** verify cross-namespace dependencies: confirm common-services Postgres/Redis are Ready before deploying the app releases.

---

## Common Commands

Run from inside `deploy/` with `INSTANCE_DIR` exported (`export INSTANCE_DIR=<instance folder>`). The instance folder is copied from `deploy/template/`: `cp -r template my-dev-cluster`.

### Infrastructure (OpenTofu/Terragrunt)

```bash
bash generate_secrets.sh                      # fill secrets.yaml (never replaces a set value)
bash provision_infra.sh aws plan              # plan every part that is switched on
bash provision_infra.sh aws apply             # create all parts; writes cloud-values.yaml
bash provision_infra.sh aws destroy           # deletes LoadBalancer Services first, then destroys the parts
bash provision_infra.sh aws <part> plan|apply|destroy   # one part (network|iam|eks|storage|rds|output-file|backup|bastion|pritunl)
bash provision_infra.sh aws backend           # only the S3 state bucket (writes tf.sh)
bash provision_infra.sh aws default_sc        # make cluster.storage_class the default StorageClass
bash provision_infra.sh aws grant_admin       # cluster-admin access entry for the caller (or <principal-arn>, --list, --dry-run)
bash provision_infra.sh aws output-file apply # regenerate only cloud-values.yaml
```

A part you name explicitly runs even when its `enabled` switch in `infra.yaml` is `false`; whole-instance runs skip it.

### Application deployment (Helm)

```bash
# private images: set <image>.imagePullSecret.private: true in global-images.yaml and ghcr_username/ghcr_pat in secrets.yaml
bash deploy_services.sh deploy_all_services      # preflight, namespaces and pull secret, all releases, fix_acme_issuer_uri
bash deploy_services.sh deploy_<release>         # monitoring | common_services | keycloak | notification_service | signals | search | aggregator | campaign_manager | sunbird_rc | s3_exporter
bash deploy_services.sh create_namespaces_and_secrets
bash deploy_services.sh create_image_pull_secret [<user> <pat> <namespace> <secret-name>]
bash deploy_services.sh fetch_app_configs        # fetch schemas, consent and copy into app-configs/ without deploying
bash deploy_services.sh cleanup_all_services     # DESTRUCTIVE: deletes namespaces incl. Postgres/Redis PVCs

# Static checks
bash deploy_services.sh lint                     # realm and shell assertions + helm lint of every chart (no cluster)
bash deploy_services.sh dry_run                  # helm --dry-run of every release against the current cluster (runs preflight)
bash deploy_services.sh preflight                # tools, cluster, secrets.yaml and cloud-values.yaml are in place
```

Chain functions in one call: `bash deploy_services.sh lint dry_run`.

---

## Values-File Architecture (the seam between infra and deploy)

Config is **never injected into chart `values.yaml`**. Each `helm upgrade` layers files via repeated `-f` (later wins). Keys sit at the root level keyed by chart (`api:`, `ui:`, `aggregator-api:`, `alerting:`), so a single `-f` feeds Helm directly. The exact order for each release is in its `deploy_*` function; in general: chart defaults, `global-resources.yaml`, `global-images.yaml`, `global-values.yaml`, `<release>-overrides.yaml`, `cloud-values.yaml`, `secrets.yaml`.

| File (in `$INSTANCE_DIR`) | Committed? | Holds |
|---|---|---|
| `infra.yaml` | no (instance folder is git-ignored) | Cloud infra for `provision_infra.sh`; `deploy_services.sh` reads only `name` and `environment` (kube context check; skipped when there is no `infra.yaml`) |
| `global-values.yaml` | no | Non-secret config: hosts, network/brand, SMTP, limits, `app_configs` source (edit the **anchors at the top**) |
| `global-images.yaml` | no | Image repository, tag, pull policy |
| `global-resources.yaml` | no | Replicas, HPA, PDB, container resources (per instance) |
| `<release>-overrides.yaml` | no | Per-release settings (ingress, providers, switches) |
| `secrets.yaml` | no | Every secret; empty values filled by `generate_secrets.sh`, `UPDATE_THIS_VALUE` ones typed by hand. A key present here always reaches the cluster as written, even empty or `UPDATE_THIS_VALUE`, and wins over any override |
| `cloud-values.yaml` | no | Written by the `output-file` part: signals hosts and origins, Postgres host (when RDS), S3 bucket, IAM role |
| `app-configs/` | no | Saved copy of the fetched schemas, consent, copy and aggregator config |

`deploy/template/` is the committed starting copy of all of these. `preflight` fails if `secrets.yaml` is not generated or `cloud-values.yaml` is missing or has no S3 bucket. After changing something `cloud-values.yaml` is built from (the signals hosts, `database.enabled`), re-run `bash provision_infra.sh aws output-file apply`. How the RDS host lands in `cloud-values.yaml` is in `infra/CLAUDE.md`.

---

## Branch Strategy

Two kinds: **trunk** branches that integrate work, and **per-deployment** branches that hold one deployment's config.

**Trunk (promotion chain):** `<your-feature-branch>` → `feature` → `develop` → `main`. `main` is canonical (cut new deployment branches from here); `develop` is pre-release integration; `feature` collects in-progress work (usually the newest — check it for the latest unreleased changes).

**Per-deployment branches:** each live deployment has its own long-lived branch (from trunk), carrying only that deployment's config — network JSON schemas, image tags, public hostnames, its own instance folder. **Never deploy a customer environment from `main`; use its branch.** The set drifts over time — treat `git ls-remote --heads origin` as the source of truth, not a hardcoded list here.

## Commit messages

- Keep them short: a single Conventional Commits subject line (e.g. `fix(helm): pin the keycloak image digest`), with a brief body only when the reason isn't obvious.
- **No AI attribution.** Do not add `Co-Authored-By: Claude`, `Generated with Claude Code`, or any other AI/assistant trailer to commit messages or PR descriptions.

## Authoring pull requests

When you open a PR, include an **In Plain Terms** section in the description: a short, jargon-free explanation a non-expert teammate can follow — what the problem was and what the change does, in everyday language — alongside the usual Summary / Release Notes. Skip it only for a pure chore with no behavioural effect. This lives here as a Claude authoring rule rather than in the GitHub PR template on purpose, so PRs opened from other tools/flows aren't forced through it. (The `develop-pr-gate` still enforces only Release Notes + a `README.md`/`CLAUDE.md` update — see `.claude/rules/pr-gate.md`.)

---

## Prerequisites

| Tool | Purpose | Min version |
|---|---|---|
| `aws` CLI | credentials, S3 state | v2 |
| `tofu` (OpenTofu) | provisioning via terragrunt | 1.10+ (state locking uses `use_lockfile`) |
| `terragrunt` | OpenTofu orchestration | 0.90+ |
| `kubectl` | cluster communication | 1.24+ |
| `helm` | Kubernetes deployments | 3.13+ (`--hide-secret` on dry runs) |
| `yq` | `create_tf_backend.sh` reads infra.yaml with it | v4 |
| `jq` | fetch-configs validates the notification catalogue | 1.6+ |
| `openssl` | `generate_secrets.sh` | any |
| `python3` | the `output-file` part writes `cloud-values.yaml` with it | 3.x |
| `curl` | `fetch_app_configs` | any |
| `bash` | runs the scripts | 4.x+ |

Also needed: AWS credentials with VPC/EKS/IAM/S3 rights; a GHCR `read:packages` token (`ghcr_username` / `ghcr_pat` in `secrets.yaml`) only if an image is private (`<image>.imagePullSecret.private: true` in `global-images.yaml`; default `false` = no pull secret); DNS control to point public hosts at the Kong proxy LoadBalancer (`kubectl -n common-services get svc common-services-kong-proxy`).

---

## CI

`.github/workflows/ci.yml` runs static checks on PRs (and develop/main pushes) that touch `helm/**`, `infra/**` or `deploy/**`, with no cluster or cloud credentials:

- **helm job**: the shell and rendering assertions (`scripts/assert-realm.sh`, `assert-pull-secret.sh`, `test-image-pull-secret.sh`, `assert-generated-values.sh`, `assert-overrides.sh`, `assert-shell.sh`, the `generate_secrets.sh` check), `helm lint` on every chart, `helm template` render smoke tests with the `deploy/template/` files, promtool alert-rule tests, render assertions for notification-service and keycloak, and the DHI image checks below. `signals` renders in CI only with the network schema files that `fetch_app_configs` fetches at deploy time, which are not committed.
- **tofu job**: `tofu fmt -check -recursive`, `terragrunt hcl fmt` and `tofu validate` on every module under `infra/aws/modules/*` and `infra/azure/modules/*`. Keep the tree `tofu fmt`-clean or the job fails.

The helm job also runs a **DHI mirror drift check**: it renders monitoring + common-services and fails if any `ghcr.io/blue-dots-economy/dhi/*` ref is missing from `.github/dhi-mirror-images.txt`. That combination is an ImagePullBackOff at deploy time whose error text (`denied`) reads like a credentials problem, so it's worth catching in the PR.

This mirrors `bash deploy_services.sh lint` and adds more, gated per PR. Separately, `.github/workflows/develop-pr-gate.yml` enforces the Release-Notes + doc-update PR gate (see `.claude/rules/pr-gate.md`).

**Shared release workflows (#297).** `.github/workflows/create-release.yml` and `.github/workflows/sync-release-branch.yml` are **reusable** (`workflow_call` only); each service repo calls them through a thin caller pinned to a SHA of this repo, passing the same SHA as `automation-ref` so the scripts under `.github/scripts/{release-notes,sync-release-branch}/` match. This repo has no caller of its own. `create-release` cuts the tag only after the caller's CI passed on that commit: candidates (`YYYYMM-sN-rcN`) from `develop`, releases (`YYYYMM-sN`) from `main` (also creating `release/<sprint>`), hotfixes (`YYYYMM-sN.N`) from `release/<sprint>`; `base` applies only to `v*.*.*` / extra tags. Sprint tags publish the release-notes fragment to bluedots-docs when the caller passes `docs-token` (`DOCS_SYNC_TOKEN`): candidates open the docs PR into `develop` (the dev site, tested in UAT with the rest of the candidate), releases and hotfixes into `main` (the live site); `docs-base` overrides that. `sync-release-branch` opens `release/<sprint> → develop|feature` PRs on each push to `release/**`; it needs the repo setting that lets GitHub Actions create PRs, its PRs need a close/reopen to start CI, and they merge with a merge commit. The script tests run in `release-notes-tests.yml`. Header comments in both workflow files are the reference.

Security scanning runs on its own: `.github/workflows/security.yml` (PRs to `feature`/`develop`/`main`, pushes to `develop`/`main`, plus a monthly cron) calls the local reusable `.github/workflows/security-scan.yml` — the same workflow the other five repos consume. Almost everything it does (Trivy, gitleaks, most zizmor audits) is **report-only** and uploads SARIF to the Security tab. The one exception is a **zizmor action-pinning gate** (#154): the `workflow-lint` job's `Pinning gate` step **fails the PR** when any workflow `uses:` a GitHub Action not pinned to a full 40-char commit SHA — **GitHub-owned `actions/*` and `github/*` included** — regardless of the `block:` input, because report-only is exactly what let unpinned refs slip in. The gate reads an **offline** zizmor run (`unpinned-uses` is an offline audit); zizmor's online audits (impostor-commit, known-vulnerable-actions) were decoupled into a separate best-effort step (#168) so a GitHub-API 403/rate-limit on a cross-repo pin lookup can't abort the run and take the deterministic gate down with it.

gitleaks inputs (#253/#254): `run-gitleaks` now **defaults to `true`** (callers that never passed it were silently skipping the history scan; opting out must be explicit), and a separate **`block-secrets`** input fails the job on gitleaks findings independently of `block` — the gitleaks exit code is `block-secrets || block`, so a caller can keep CVE scanning report-only while making committed secrets blocking (set it only once the repo's history is triaged, or every PR goes red). The gitleaks image is **pinned by digest** (`ghcr.io/gitleaks/gitleaks@sha256:…`), and the step **fails closed**: if the log doesn't report at least one commit scanned (shallow clone, mount/ownership failure) the job fails even with `block: false`, rather than passing as a clean scan. This repo's own caller passes `run-gitleaks: true`, `block: false` and no `block-secrets`, so its gitleaks findings stay report-only.

---

## Inspect & Debug

```bash
kubectl get sc                                  # gp3 (default); gp2 not default
kubectl -n common-services get pods,svc,pvc
kubectl -n signals get pods,svc,ingress
kubectl -n bd-notifications get pods
kubectl -n bd-discover get pods
kubectl -n aggregator get pods,svc,ingress
helm list -A
kubectl get clusterissuer letsencrypt-prod
kubectl get certificate -A                      # READY=True once ACME completes
kubectl get challenge -A                        # if stuck, see the cert-manager ACME workaround in helm/CLAUDE.md
kubectl -n common-services get secret data-postgres -o yaml
```

See [DEPLOYMENT.md → Troubleshooting](DEPLOYMENT.md#troubleshooting) for the symptom-to-fix table.

---

## New Environment

1. `cd deploy && cp -r template my-dev-cluster && export INSTANCE_DIR=my-dev-cluster`
2. Edit `infra.yaml`, and the anchors at the top of `global-values.yaml` (hosts first).
3. `bash generate_secrets.sh`, then `bash provision_infra.sh aws apply` (infra), then `bash deploy_services.sh deploy_all_services` (apps).

The full steps are in [DEPLOYMENT.md](DEPLOYMENT.md). To serve a new network or brand, see [docs/services-reference.md](docs/services-reference.md#new-network-or-brand).

---

## Files to Know

- `DEPLOYMENT.md` — the single guide: Part 1 creates the infra, Part 2 deploys the services; also day-2 changes, rollback, troubleshooting.
- `docs/infra-reference.md` — every `infra.yaml` key. `docs/services-reference.md` — `global-values.yaml`, `global-images.yaml`, `secrets.yaml` and the `<release>-overrides.yaml` files, with a pointer to each `helm/<chart>/README.md` for deep config.
- `docs/dhi/monitoring-dhi-verification.md` — the manifest-diff analysis behind the monitoring chart's DHI-driven version bump (kube-prometheus-stack, loki, alloy, metrics-server): what changed, what it fixed, what it broke, what it deliberately does not disturb, and why rollback is a chart downgrade, not a tag revert.
- `deploy/provision_infra.sh`, `deploy/deploy_services.sh`, `deploy/generate_secrets.sh` — the three entrypoints (infra, Helm deploy, secrets). `deploy/template/` is the committed starting copy of an instance folder.
- `$INSTANCE_DIR/global-values.yaml` — single source of truth for app config (edit the anchors only); infra config is in `infra.yaml`.
- `infra/aws/scripts/grant-cluster-admin.sh` (run as `deploy/provision_infra.sh aws grant_admin`) — gives an IAM principal (default: whoever runs it) `AmazonEKSClusterAdminPolicy` via an EKS **access entry**, replacing the manual console step. Resolves the STS-session ARN to the role's real IAM ARN via `iam:GetRole` — **path included**, since `CreateAccessEntry` validates against IAM and a pathless SSO role ARN fails with `InvalidParameterException` (stripping the path is the aws-auth ConfigMap rule, not this one). Idempotent; `--dry-run` works before the cluster exists. See `infra/CLAUDE.md`.
- `deploy/template/global-resources.yaml` — replica/HPA/PDB/resource defaults; each instance keeps its own copy.
- `scripts/create-permissions-boundary.sh` + `scripts/permissions-boundary.json` — **admin-only, once per AWS account**: creates the IAM permissions-boundary policy every role in this repo attaches to. `--name` is required and has no default so each org owns its own policy; the name then goes in `infra.yaml` as `aws.permissions_boundary_policy_name`. Create-only (`--verify` to diff, `--update` to republish deliberately) because a new default version silently re-caps every attached role. Never run by `provision_infra.sh`.
- `scripts/build-realm.sh` — builds the shared deployment realm from an app repo's local-dev realm (applies the production-hardening transform). `scripts/assert-realm.sh` — the invariants CI enforces on it.
- `dockerfiles/` — the **shared base images** this repo builds, one directory each, built by **manual `workflow_dispatch` or a release tag** (`v*.*.*` / `20*-s*-rc*`; postgres and keycloak never on branch push/PR: rarely-rebuilt base images, deliberately outside app CI/CD). `opa-envoy` also builds on a merged change to its own files. Rationale lives in each `Dockerfile` header; pin the resulting tag in `global-images.yaml`.
  - **Build-only scan (#276):** dispatching either workflow from `main` with `push: false` builds the image locally (linux/amd64), Trivy-scans it and uploads the SARIF without publishing anything — the way to refresh `main`'s image findings in the Security tab, since release-tag runs upload against the tag ref and never move `main`'s results.
  - `dockerfiles/opa-envoy/` → `ghcr.io/<owner>/opa-envoy` — the DHI OPA base plus the upstream Envoy-plugin `opa` binary, for the aggregator api's RBAC edge sidecar. Workflow: `build-opa-envoy-image.yml`. Details: `helm/CLAUDE.md` → *Aggregator RBAC*.
  - `dockerfiles/minio/` + `dockerfiles/minio-mc/` → `ghcr.io/<owner>/minio` and `minio-mc` — MinIO server and `mc`, built from the pinned upstream source tag (commit-verified) on the DHI busybox mirror, because quay.io/minio/* is no longer publicly pullable. Used only when `minio.enabled` in common-services. Workflow: *Build MinIO images*; bump the tag in each Dockerfile and in `helm/common-services/values.yaml`. New GHCR packages are private by default: make them public or set `minio.imagePullSecrets`.
  - `dockerfiles/postgres/` → `ghcr.io/<owner>/postgres-pgvector` — Bitnami PG 17 + portable pgvector (the AVX-512 `SIGILL` fix) + `pg_partman` (notification-service partitioning). Workflow: *Build Postgres pgvector image*.
  - `dockerfiles/keycloak/` → `ghcr.io/<owner>/keycloak-server` — upstream Keycloak + the **OTP authenticator SPI**, `kc.sh build`-indexed at image build time so pods boot `start --optimized`. Workflow: *Build Keycloak image*. **Do not drop the jar:** the shared realm's browser flows bind to provider ids that exist only when it loads (`otp-identifier-form`, `otp-channel-choice-form`), so realm import *and* the entitlement-gate Job fail on unknown provider ids rather than quietly degrading to password login. Jar provenance + bump steps: `dockerfiles/keycloak/providers/README.md`.
- `.github/dhi-mirror-images.txt` + `.github/workflows/mirror-dhi-images.yml` — the **third-party** Docker Hardened Images (cert-manager, metrics-server, the whole monitoring stack) copied byte-for-byte from `dhi.io` into `ghcr.io/<owner>/dhi/*`, because dhi.io refuses anonymous pulls and those charts have the *kubelet* do the pull. Distinct from `dockerfiles/` above, which **builds** images: this only **copies** them, digests unchanged, via `regctl image copy --referrers --digest-tags` so the SBOM/provenance/signature travel too. Our own service images need none of this — they are built *from* a DHI base in each app repo's CI. Pinned in `helm/common-services/values.yaml` and `helm/monitoring/values.yaml` as chart defaults; cert-manager and metrics-server specifically are **not** overridden in `global-images.yaml` (a per-env override there would silently escape the CI mirror check). Redis is the one exception — its `dhi/*` tag IS also set in `global-images.yaml`, with a comment there that it must stay in step with the chart default, since that overlay is layered after the chart and wins. DHI publishes **only current versions**, so the charts were bumped to match the images rather than the reverse (kube-prometheus-stack 65.1.1→88.5.2, loki 6.7.1→7.3.0, alloy 1.8.2→1.11.1, metrics-server 3.12.1→3.14.0) — pinning a DHI image into a chart built for an older app version is what produced the kube-state-metrics readiness failure. CI guards this from both directions: a rendered `dhi/*` ref missing from the mirror list fails, **and** any rendered image that is neither mirrored nor listed in `.github/dhi-exempt-images.txt` (with a reason) fails — the second check exists because the first one is blind to a chart bump *adding* an unhardened container, which is how loki 7.x quietly introduced `kiwigrid/k8s-sidecar`.
- **`campaign-manager` client (shared realm).** A coordinator uses the browser flow on this
  client to get a token for the org-scoped campaign routes. It also has a service account:
  `/v1/campaign/dump` (the S3 export reader) takes only that client-credentials token, and
  `assert-realm.sh` fails if it is turned off. The
  browser flow bound to **`aggregator-otp-browser`** is load-bearing: coordinators have **no
  password**, so bound to anything else, Keycloak serves its default username+password login and
  nobody can complete it — the same degradation the OTP SPI note above warns about. Do **not**
  bind `aggregator-portal-browser`; it layers the portal entitlement gate on top and locks
  these coordinators out. `assert-realm.sh` asserts both the binding and its target.
  Callback URLs come from `keycloak.campaignManagerRedirectUris` (comma-separated, per
  environment); unset fails the realm render deliberately rather than deploying a broken login.
  Existing realms are not covered by import — see `adhoc-scripts/campaign-manager-keycloak-setup`.
- **Keycloak image ownership:** the *server* image is built here (it is network-agnostic and serves both DPGs). The *theme* init image stays in `aggregator-dpg` (`infra/keycloak/build-theme-image.sh`, `keycloak-theme-build.yaml`) because its brand strings come from that repo's `config/<network>[/<brand>]/keycloak.env`. Both are wired in `global-images.yaml` under `keycloak:`. The app repos still keep their own `infra/keycloak/providers/` jar copy for **local dev only** (stock image + bind-mount + `start-dev`) — those trees are developer-local and not upstream of `dockerfiles/keycloak/`, the same relationship `scripts/build-realm.sh` documents for the realm JSON.
- `infra/CLAUDE.md`, `helm/CLAUDE.md` — subsystem detail for the two halves.
- `README.md` / `helm/README.md` — overview; each parent chart `helm/<chart>/README.md` documents that chart's values.
