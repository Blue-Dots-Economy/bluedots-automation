# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

**bluedots-automation** is the infrastructure-as-code and deployment system for the Blue Dots Economy platform. It does two things:

1. **Provisions AWS EKS infrastructure** using OpenTofu + Terragrunt (`opentofu/aws/`).
2. **Deploys the application stack** to Kubernetes using Helm (`helm/`).

Both are driven by a **single `install.sh`** in the per-environment directory (`opentofu/aws/<env>/install.sh`). See [docs/deployment_guide.md](docs/deployment_guide.md) for the end-to-end runbook.

> ⚠️ **There is no Makefile.** Older docs referenced `make install` / `make platform-install`; those targets are gone — `install.sh` is the only entrypoint. Treat any `make ...` in stray READMEs/comments as stale. **install.sh and docs/deployment_guide.md are the source of truth.**

**Subsystem docs** (auto-load when you work in that tree — read before making changes there):
- **`opentofu/CLAUDE.md`** — Terragrunt module structure, provision order, network topology, EKS placement/capacity, RDS auto-wiring, private-cluster access (Pritunl + bastion), infra state.
- **`helm/CLAUDE.md`** — Kong ingress + CRD gotcha, cert-manager ACME workaround, actingOrgId step, consent-config ConfigMap delivery, org-hierarchy flag, chart structure, image pull secrets.
- **`.claude/rules/pr-gate.md`** — the develop-PR docs/release-notes gate (path-scoped to `.github/**`).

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

## ⚠️ CRITICAL: Directory vs Chart vs Release vs Namespace

Release name and namespace **match the directory name**. Only the Helm **chart name** (`name:` in `Chart.yaml`) differs — and it differs for every app chart. So when `helm list`, logs, or templates say **`dpg`**, that's the **Signals** chart in `helm/signals/`.

| Directory              | Chart `name`     | Release           | Namespace         | Purpose |
|------------------------|------------------|-------------------|-------------------|---------|
| `helm/monitoring/`     | `monitoring`     | `monitoring`      | `monitoring`      | Prometheus + Alertmanager + Loki + Alloy + Jaeger + Grafana |
| `helm/common-services/`| `platform`       | `common-services` | `common-services` | Cluster-wide: **Kong** ingress, cert-manager, shared Postgres (org **portable-pgvector** image, #93), Redis, metrics-server |
| `helm/keycloak/`       | `keycloak-platform` | `keycloak`     | **`common-services`** | **Shared Keycloak — one realm holding BOTH DPGs' clients.** The one place release name ≠ namespace: it is a common service, so it lives in the common-services namespace. |
| `helm/signals/`        | `dpg`            | `signals`         | `signals`         | Signals stack (api, ui, notification-service, search) |
| `helm/aggregator/`     | `aggregator-dpg` | `aggregator`      | `aggregator`      | Aggregator portal (web/BFF, api, worker) — Keycloak moved to its own release |
| `helm/campaign-manager/` | `campaign-manager` | `campaign-manager` | `campaign-manager` | Campaign Manager (app, raya-sync, platform-sync), **off by default** (`global.enabled` in `campaign-manager-overrides.yaml`). See `helm/campaign-manager/README.md` |

Namespaces / releases / values-file paths are overridable via env vars (`CS_NS`, `SIGNALS_NS`, `CS_REL`, `GLOBAL_VALUES`, …) — see [docs/deployment_guide.md → Command reference](docs/deployment_guide.md#command-reference).

---

## Deploy Order (STRICT)

`deploy_all_services` runs charts in this order; **common-services → keycloak → signals → aggregator** is mandatory:

1. **`monitoring`** — first so metrics/alerts are live from the start (its `kube-prometheus-stack` also ships the ServiceMonitor/PodMonitor/PrometheusRule CRDs others rely on). Functionally optional but deployed first by default.
2. **`common-services`** — owns the Kong ingress controller, cert-manager + `letsencrypt-prod` ClusterIssuer, and shared Postgres/Redis. Without it, other Ingresses sit Pending and ACME challenges fail.
3. **`keycloak`** — the shared realm for both DPGs. **Must be its own release, not a subchart of `common-services`.** The `keycloak` database is created by common-services' `postgres-bootstrap-job`, a **post-install hook**; Helm with `--wait` waits for main resources to be Ready *before* running post-install hooks, so a Keycloak Deployment inside that release would crash-loop on the missing database while the hook that creates it never runs — the release deadlocks and times out. Keeping it a later release means the database already exists. Do not "simplify" this back in.
4. **`signals`** — connects to the shared DBs in `common-services`. Its api asserts Keycloak config at boot (`AUTH_PROVIDER=keycloak` is the only supported value since signals-dpg#757 retired better-auth), hence keycloak first.
5. **`aggregator`** — same shared DBs; needs the `actingOrgId` manual step after signals — see `helm/CLAUDE.md`.

Each `deploy_*` runs `helm upgrade --install … --wait`, so it blocks on its own pods but does **not** verify cross-namespace deps — confirm common-services Postgres/Redis are Ready before deploying signals/aggregator.

---

## Common Commands

All commands run from the **environment directory** (`opentofu/aws/<env>/`). On trunk branches only `template/` exists — copy it: `cp -R opentofu/aws/template opentofu/aws/dev && cd opentofu/aws/dev`.

### Infrastructure (OpenTofu/Terragrunt)

```bash
bash install.sh                          # full bootstrap: create_tf_backend → create_tf_resources → apply_default_sc
bash install.sh create_tf_backend        # create S3 tfstate bucket, write tf.sh
bash install.sh create_tf_resources      # source tf.sh + terragrunt run --all apply + write kubeconfig
bash install.sh apply_default_sc         # make STORAGE_CLASS_TYPE the default StorageClass (demote the rest)
bash install.sh destroy_tf_resources     # terragrunt run --all destroy
bash install.sh plan_tf_eks              # plan/apply one module (network|eks|iam|storage|random_passwords|rds|output-file|backup|bastion|pritunl)
bash install.sh apply_tf_output_file     # regenerate just the generated values files
bash install.sh apply_tf_pritunl         # bring up just the VPN host (ignores pritunl_enabled)
bash install.sh apply_tf_bastion         # bring up just the bastion (ignores bastion_enabled)
```

### Application Deployment (Helm)

```bash
# private images: set <image>.imagePullSecret.private: true in global-images.yaml and ghcr_username/ghcr_pat in secrets.yaml
bash install.sh deploy_all_services       # preflight → ns+secrets → monitoring → common-services → keycloak → signals → aggregator → fix_acme_issuer_uri
bash install.sh create_namespaces_and_secrets   # namespaces + ghcr-pull secret in each
bash install.sh create_image_pull_secret [<user> <pat> <namespace> <secret-name>]   # one namespace / custom login
bash install.sh deploy_monitoring
bash install.sh deploy_common_services    # applies Kong CRDs first, then helm --wait
bash install.sh deploy_keycloak           # shared realm, into the common-services ns
bash install.sh deploy_signals
bash install.sh deploy_aggregator
bash install.sh cleanup_all_services      # DESTRUCTIVE: deletes namespaces incl. Postgres/Redis PVCs

# Static checks (no cluster needed for lint)
bash install.sh lint                      # realm assertions + helm lint all 6 charts
bash install.sh dry_run                   # helm --dry-run all 6 against current cluster (runs preflight first)
bash install.sh preflight                 # verify helm + kubectl + cluster + generated values files exist
```

Chain functions in one call: `bash install.sh lint dry_run`.

---

## Values-File Architecture (the seam between infra and deploy)

Config is **never injected into chart `values.yaml`**. Each `helm upgrade` layers files via repeated `-f` (later wins). Keys sit at **root level keyed by chart** (`api:`, `ui:`, `aggregator-api:`, `alerting:`), so a single `-f` feeds Helm directly — no `yq` slicing (which is why `preflight` no longer needs `yq`).

| File | Source | Committed? | Holds |
|------|--------|-----------|-------|
| chart `values.yaml` | in repo | yes | chart defaults / structure |
| `helm/global-resources.yaml` | in repo, **shared across all envs** | yes | replica counts, HPA, PDB, container resources |
| `<env>/global-images.yaml` | in repo, **per-env** | yes | image `repository` / `tag` / `pullPolicy` |
| `<env>/global-values.yaml` | in repo, **per-env, user-edited** | yes | non-secret config: hosts, network/brand, SMTP, MSG91, DB sizing, app config (edit **anchors at the top only**) |
| `<env>/global-secrets.yaml` | **generated** by `output-file` module | **no** (gitignored) | all secrets (PG/Redis/auth passwords) |
| `<env>/global-cloud-values.yaml` | **generated** by `output-file` module | **no** (gitignored) | cloud outputs + computed hosts/origins + **RDS Postgres host** (when provisioned) |

`preflight` fails if the two generated files are missing → run `bash install.sh create_tf_resources` (or `terragrunt run --all apply`) first. After editing config that feeds them, regenerate only them with `bash install.sh apply_tf_output_file`. How the RDS host lands in `global-cloud-values.yaml` is in `opentofu/CLAUDE.md`.

---

## Branch Strategy

Two kinds: **trunk** branches that integrate work, and **per-deployment** branches that hold one deployment's config.

**Trunk (promotion chain):** `<your-feature-branch>` → `feature` → `develop` → `main`. `main` is canonical (cut new deployment branches from here); `develop` is pre-release integration; `feature` collects in-progress work (usually the newest — check it for the latest unreleased changes).

**Per-deployment branches:** each live deployment has its own long-lived branch (from trunk), carrying only that deployment's config — network JSON schemas, image tags, public hostnames, its own `opentofu/aws/<env>/`. **Never deploy a customer environment from `main`; use its branch.** The set drifts over time — treat `git ls-remote --heads origin` as the source of truth, not a hardcoded list here. As of 2026-07 the prod/live deployment branches are `blue-dots-prod`, `orange-dot-prod`, and `private-cluster` (`purple-dots-prod`, on the old `helmcharts/` layout, has been retired from the remote).

## Commit messages

- Keep them short: a single Conventional Commits subject line (e.g. `fix(helm): pin the keycloak image digest`), with a brief body only when the reason isn't obvious.
- **No AI attribution.** Do not add `Co-Authored-By: Claude`, `Generated with Claude Code`, or any other AI/assistant trailer to commit messages or PR descriptions.

## Authoring pull requests

When you open a PR, include an **In Plain Terms** section in the description: a short, jargon-free explanation a non-expert teammate can follow — what the problem was and what the change does, in everyday language — alongside the usual Summary / Release Notes. Skip it only for a pure chore with no behavioural effect. This lives here as a Claude authoring rule rather than in the GitHub PR template on purpose, so PRs opened from other tools/flows aren't forced through it. (The `develop-pr-gate` still enforces only Release Notes + a `README.md`/`CLAUDE.md` update — see `.claude/rules/pr-gate.md`.)

---

## Prerequisites

| Tool | Purpose | Min Version |
|------|---------|-------------|
| `aws` CLI | credentials, S3 tfstate | v2 |
| `tofu` (OpenTofu) | provisioning via terragrunt | 1.6+ |
| `terragrunt` | OpenTofu orchestration | 0.90+ |
| `kubectl` | cluster communication | ≥ 1.24 |
| `helm` | Kubernetes deployments | v3.12+ |
| `bash` | runs `install.sh` | 4.x+ |

`yq` is **no longer required** (per-chart value slicing was removed). Also need: AWS creds with VPC/EKS/IAM/S3 rights; a GHCR `read:packages` token (`ghcr_username` / `ghcr_pat` in `<env>/secrets.yaml`) only if an image is private (`<image>.imagePullSecret.private: true` in `global-images.yaml`; default `false` = no pull secret); DNS control to point public hosts at the Kong proxy LoadBalancer (`kubectl -n common-services get svc common-services-kong-proxy`).

---

## CI

`.github/workflows/ci.yml` runs static checks on PRs (and develop/main pushes) that touch `helm/**` or `opentofu/**` — no cluster or cloud creds:

- **helm job** — `scripts/assert-realm.sh` (shared-realm invariants), `helm lint` on all six charts, plus `helm template` render smoke-test on monitoring/common-services/keycloak/aggregator/campaign-manager. `signals` is lint-only in CI because its `helm template` needs the network schema files `install.sh` fetches at deploy time (`fetch_signals_configs`), which aren't committed.
- **tofu job** — a blocking `tofu fmt -check -recursive` plus `tofu validate` (with `-backend=false`, provider plugins cached) on every module in `opentofu/aws/modules/*`. Keep the tree `tofu fmt`-clean or the job fails.

The helm job also runs a **DHI mirror drift check**: it renders monitoring + common-services and fails if any `ghcr.io/blue-dots-economy/dhi/*` ref is missing from `.github/dhi-mirror-images.txt`. That combination is an ImagePullBackOff at deploy time whose error text (`denied`) reads like a credentials problem, so it's worth catching in the PR.

This mirrors `bash install.sh lint` but gates it per-PR. Separately, `.github/workflows/develop-pr-gate.yml` enforces the Release-Notes + doc-update PR gate (see `.claude/rules/pr-gate.md`).

**Shared release workflows (#297).** `.github/workflows/create-release.yml` and `.github/workflows/sync-release-branch.yml` are **reusable** (`workflow_call` only); each service repo calls them through a thin caller pinned to a SHA of this repo, passing the same SHA as `automation-ref` so the scripts under `.github/scripts/{release-notes,sync-release-branch}/` match. This repo has no caller of its own. `create-release` cuts the tag only after the caller's CI passed on that commit: candidates (`YYYYMM-sN-rcN`) from `develop`, releases (`YYYYMM-sN`) from `main` (also creating `release/<sprint>`), hotfixes (`YYYYMM-sN.N`) from `release/<sprint>`; `base` applies only to `v*.*.*` / extra tags. Sprint tags publish the release-notes fragment to bluedots-docs when the caller passes `docs-token` (`DOCS_SYNC_TOKEN`): candidates open the docs PR into `develop` (the dev site, tested in UAT with the rest of the candidate), releases and hotfixes into `main` (the live site); `docs-base` overrides that. `sync-release-branch` opens `release/<sprint> → develop|feature` PRs on each push to `release/**`; it needs the repo setting that lets GitHub Actions create PRs, its PRs need a close/reopen to start CI, and they merge with a merge commit. The script tests run in `release-notes-tests.yml`. Header comments in both workflow files are the reference.

Security scanning runs on its own: `.github/workflows/security.yml` (PRs to `feature`/`develop`/`main`, pushes to `develop`/`main`, plus a monthly cron) calls the local reusable `.github/workflows/security-scan.yml` — the same workflow the other five repos consume. Almost everything it does (Trivy, gitleaks, most zizmor audits) is **report-only** and uploads SARIF to the Security tab. The one exception is a **zizmor action-pinning gate** (#154): the `workflow-lint` job's `Pinning gate` step **fails the PR** when any workflow `uses:` a GitHub Action not pinned to a full 40-char commit SHA — **GitHub-owned `actions/*` and `github/*` included** — regardless of the `block:` input, because report-only is exactly what let unpinned refs slip in. The gate reads an **offline** zizmor run (`unpinned-uses` is an offline audit); zizmor's online audits (impostor-commit, known-vulnerable-actions) were decoupled into a separate best-effort step (#168) so a GitHub-API 403/rate-limit on a cross-repo pin lookup can't abort the run and take the deterministic gate down with it.

gitleaks inputs (#253/#254): `run-gitleaks` now **defaults to `true`** (callers that never passed it were silently skipping the history scan; opting out must be explicit), and a separate **`block-secrets`** input fails the job on gitleaks findings independently of `block` — the gitleaks exit code is `block-secrets || block`, so a caller can keep CVE scanning report-only while making committed secrets blocking (set it only once the repo's history is triaged, or every PR goes red). The gitleaks image is **pinned by digest** (`ghcr.io/gitleaks/gitleaks@sha256:…`), and the step **fails closed**: if the log doesn't report at least one commit scanned (shallow clone, mount/ownership failure) the job fails even with `block: false`, rather than passing as a clean scan. This repo's own caller passes `run-gitleaks: true`, `block: false` and no `block-secrets`, so its gitleaks findings stay report-only.

---

## Inspect & Debug

```bash
kubectl get sc                                  # gp3 (default); gp2 not default
kubectl -n common-services get pods,svc,pvc
kubectl -n signals get pods,svc,ingress
kubectl -n aggregator get pods,svc,ingress
helm list -A                                    # monitoring, common-services, signals, aggregator
kubectl get clusterissuer letsencrypt-prod
kubectl get certificate -A                      # READY=True once ACME completes
kubectl get challenge -A                        # if stuck, see cert-manager ACME workaround in helm/CLAUDE.md
kubectl -n common-services get secret data-postgres -o yaml
```

See [docs/deployment_guide.md → Troubleshooting](docs/deployment_guide.md#troubleshooting) for the symptom→fix table.

---

## New Environment

1. Copy `opentofu/aws/template/` to `opentofu/aws/<env>/` (env name = directory basename, read by `install.sh`).
2. Edit `opentofu/aws/<env>/global-values.yaml` (anchors at the top).
3. `cd opentofu/aws/<env> && bash install.sh` (infra), then `bash install.sh deploy_all_services` (apps).

For a full new-instance / new-network launch (network.json, brand assets, terms & policies, domains, auth channels), follow [docs/deployment_guide_reference.md](docs/deployment_guide_reference.md).

---

## Files to Know

- `docs/deployment_guide.md` — authoritative end-to-end runbook: first-time deploy, day-2 config/secret/infra changes, `install.sh` command reference, troubleshooting.
- `docs/deployment_guide_reference.md` — reference companion to `docs/deployment_guide.md`: which extra values to set (and where) for a new environment / network / brand — network.json, consent, brand skin, domains, auth-channel secrets, image tags.
- `docs/dhi/monitoring-dhi-verification.md` — the manifest-diff analysis behind the monitoring chart's DHI-driven version bump (kube-prometheus-stack, loki, alloy, metrics-server): what changed, what it fixed, what it broke, what it deliberately does not disturb, and why rollback is a chart downgrade, not a tag revert.
- `opentofu/aws/<env>/install.sh` — single entrypoint for infra **and** Helm deploy (function dispatcher).
- `opentofu/aws/<env>/global-values.yaml` — single source of truth for cluster + app config (edit anchors only).
- `infra/aws/scripts/grant-cluster-admin.sh` (run as `deploy/provision_infra.sh aws grant_admin`) — gives an IAM principal (default: whoever runs it) `AmazonEKSClusterAdminPolicy` via an EKS **access entry**, replacing the manual console step. Resolves the STS-session ARN to the role's real IAM ARN via `iam:GetRole` — **path included**, since `CreateAccessEntry` validates against IAM and a pathless SSO role ARN fails with `InvalidParameterException` (stripping the path is the aws-auth ConfigMap rule, not this one). Idempotent; `--dry-run` works before the cluster exists. See `opentofu/CLAUDE.md`.
- `helm/global-resources.yaml` — shared replica/HPA/PDB/resource overrides across all envs.
- `scripts/create-permissions-boundary.sh` + `scripts/permissions-boundary.json` — **admin-only, once per AWS account**: creates the IAM permissions-boundary policy every role in this repo attaches to. `--name` is required and has no default so each org owns its own policy; the name then goes in `<env>/global-values.yaml` as `permissions_boundary_policy_name`. Create-only (`--verify` to diff, `--update` to republish deliberately) because a new default version silently re-caps every attached role. Never run by `install.sh`.
- `scripts/build-realm.sh` — builds the shared deployment realm from an app repo's local-dev realm (applies the production-hardening transform). `scripts/assert-realm.sh` — the invariants CI enforces on it.
- `dockerfiles/` — the **shared base images** this repo builds, one directory each, built by **manual `workflow_dispatch` or a release tag** (`v*.*.*` / `20*-s*-rc*`; postgres and keycloak never on branch push/PR: rarely-rebuilt base images, deliberately outside app CI/CD). `opa-envoy` also builds on a merged change to its own files. Rationale lives in each `Dockerfile` header; pin the resulting tag in `<env>/global-images.yaml`.
  - **Build-only scan (#276):** dispatching either workflow from `main` with `push: false` builds the image locally (linux/amd64), Trivy-scans it and uploads the SARIF without publishing anything — the way to refresh `main`'s image findings in the Security tab, since release-tag runs upload against the tag ref and never move `main`'s results.
  - `dockerfiles/opa-envoy/` → `ghcr.io/<owner>/opa-envoy` — the DHI OPA base plus the upstream Envoy-plugin `opa` binary, for the aggregator api's RBAC edge sidecar. Workflow: `build-opa-envoy-image.yml`. Details: `helm/CLAUDE.md` → *Aggregator RBAC*.
  - `dockerfiles/postgres/` → `ghcr.io/<owner>/postgres-pgvector` — Bitnami PG 17 + portable pgvector (the AVX-512 `SIGILL` fix) + `pg_partman` (notification-service partitioning). Workflow: *Build Postgres pgvector image*.
  - `dockerfiles/keycloak/` → `ghcr.io/<owner>/keycloak-server` — upstream Keycloak + the **OTP authenticator SPI**, `kc.sh build`-indexed at image build time so pods boot `start --optimized`. Workflow: *Build Keycloak image*. **Do not drop the jar:** the shared realm's browser flows bind to provider ids that exist only when it loads (`otp-identifier-form`, `otp-channel-choice-form`), so realm import *and* the entitlement-gate Job fail on unknown provider ids rather than quietly degrading to password login. Jar provenance + bump steps: `dockerfiles/keycloak/providers/README.md`.
- `.github/dhi-mirror-images.txt` + `.github/workflows/mirror-dhi-images.yml` — the **third-party** Docker Hardened Images (cert-manager, metrics-server, the whole monitoring stack) copied byte-for-byte from `dhi.io` into `ghcr.io/<owner>/dhi/*`, because dhi.io refuses anonymous pulls and those charts have the *kubelet* do the pull. Distinct from `dockerfiles/` above, which **builds** images: this only **copies** them, digests unchanged, via `regctl image copy --referrers --digest-tags` so the SBOM/provenance/signature travel too. Our own service images need none of this — they are built *from* a DHI base in each app repo's CI. Pinned in `helm/common-services/values.yaml` and `helm/monitoring/values.yaml` as chart defaults; cert-manager and metrics-server specifically are **not** overridden in `<env>/global-images.yaml` (a per-env override there would silently escape the CI mirror check). Redis is the one exception — its `dhi/*` tag IS also set in `<env>/global-images.yaml`, with a comment there that it must stay in step with the chart default, since that overlay is layered after the chart and wins. DHI publishes **only current versions**, so the charts were bumped to match the images rather than the reverse (kube-prometheus-stack 65.1.1→88.5.2, loki 6.7.1→7.3.0, alloy 1.8.2→1.11.1, metrics-server 3.12.1→3.14.0) — pinning a DHI image into a chart built for an older app version is what produced the kube-state-metrics readiness failure. CI guards this from both directions: a rendered `dhi/*` ref missing from the mirror list fails, **and** any rendered image that is neither mirrored nor listed in `.github/dhi-exempt-images.txt` (with a reason) fails — the second check exists because the first one is blind to a chart bump *adding* an unhardened container, which is how loki 7.x quietly introduced `kiwigrid/k8s-sidecar`.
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
- **Keycloak image ownership:** the *server* image is built here (it is network-agnostic and serves both DPGs). The *theme* init image stays in `aggregator-dpg` (`infra/keycloak/build-theme-image.sh`, `keycloak-theme-build.yaml`) because its brand strings come from that repo's `config/<network>[/<brand>]/keycloak.env`. Both are wired in `<env>/global-images.yaml` under `keycloak:`. The app repos still keep their own `infra/keycloak/providers/` jar copy for **local dev only** (stock image + bind-mount + `start-dev`) — those trees are developer-local and not upstream of `dockerfiles/keycloak/`, the same relationship `scripts/build-realm.sh` documents for the realm JSON.
- `opentofu/CLAUDE.md`, `helm/CLAUDE.md` — subsystem detail for the two halves.
- `README.md` / `helm/README.md` / per-chart `helm/*/README.md` — overview + per-chart standalone deploy instructions.
