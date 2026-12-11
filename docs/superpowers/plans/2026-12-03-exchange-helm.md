# Plan: Exchange Layer on Helm (adapter, registry, OpenBao secrets)

**Date:** 2026-12-03
**Branch:** `feat/exchange-helm-charts` (from `develop` 6fa0066)
**Related:** Blue-Dots-Economy/exchange-adapter#1 (R1.1), #7 (R1.7 Live deployment). There is no bluedots-automation issue yet.
**Source charts:** OpenAgriNet/helmcharts `main` fb56e75

> **Superseded in part (2026-12-11) by exchange-adapter `docs/plans/R1.7-Implementation-Plan.md`.**
> Keys are no longer delivered through External Secrets and `simplekeymanager`: the
> adapter reads its keyset from OpenBao over its own AppRole, and `exchange-keygen`
> creates it. Removed with that: the registry-seed subchart (the handshake tooling
> fills the registry), `manage-secrets.py`, `resolve-key-ids.sh` and
> `push_openbao_secrets`. Current state and operator steps: `helm/exchange/README.md`.

## 1. Goal

Deploy the Blue Dots exchange layer with `install.sh`:
- The exchange adapter.
- Its own Sunbird RC registry.
- The registry seed Job.
- The OpenBao + External Secrets flow that gives the adapter its signing keys.

This is done by porting the OAN charts to this repo's conventions.

## 2. Decisions this plan assumes

| # | Decision |
|---|---|
| A1 | One Sunbird RC registry **per exchange** |
| A2 | Adapter and registry in **one release**, `exchange`, namespace `exchange` |
| A3 | Registry has **no auth, no Keycloak** (`authenticationEnabled: false` in `registry` and `registry-seed`) |
| A4 | Registry uses the **shared Postgres** from common-services (database and role created by the bootstrap Job) |
| A5 | Sunbird RC image `ghcr.io/sunbird-rc/sunbird-rc-core:v2.1.0` |
| A6 | Port OAN's ingress; add this repo's Kong rules (force-SSL, HSTS, rate-limit tier) |
| A7 | Secrets via **OpenBao + External Secrets**, as in OAN |
| A8 | **The adapter never talks to OpenBao.** ESO copies the keys into a Kubernetes Secret and the adapter reads it through `simplekeymanager`. |
| A9 | Vendor OAN's `common` library chart unchanged |
| A10 | **Monitoring is deferred** to the last phase |

## 3. Target layout

```
helm/
├── external-secrets/                NEW release "external-secrets", namespace "external-secrets"   (built)
│   └── charts/external-secrets/     upstream 0.10.7, unmodified; fullnameOverride external-secrets
├── openbao/                         NEW release "openbao", namespace "openbao"   (built)
│   └── charts/
│       ├── openbao-tls/             ported (cert-manager Issuers + Certificates)
│       ├── openbao/                 upstream 0.29.6 (OpenBao 2.6.3); fullnameOverride openbao
│       └── openbao-cluster-secret-store/   ported; ESO's CRD already exists from the release before
└── exchange/                        NEW release "exchange", namespace "exchange"
    ├── Chart.yaml                   deps below, each with a unique alias
    ├── charts/
    │   ├── common/                  vendored unchanged (library)
    │   ├── adapter/                 ported from adapter-service 0.9.1
    │   ├── registry/                ported from registry 0.6.1
    │   ├── registry-seed/           ported from registry-seed 0.2.0
    │   └── externalsecrets/         ported from openbao-secrets 0.1.1
    ├── templates/                   umbrella-level: kong-hsts-plugin.yaml
    ├── values.yaml
    └── README.md
```

**Subchart aliases must be unique across the whole stack.** `global-images.yaml` and `global-resources.yaml` are keyed at the root by subchart alias, and `api`, `keycloak`, `postgresql` and `redis` are already taken. Use:
- `exchange-adapter`
- `exchange-registry`
- `exchange-registry-seed`
- `exchange-externalsecrets`

Deploy order after this plan:

monitoring → common-services → keycloak → signals → **external-secrets → openbao → (keys pushed) → exchange** → aggregator → campaign-manager  (the bold part runs only when `_exchange_enabled: true`)

## 4. Phases

Each phase ends in a state that passes `helm lint` and `helm template`, and can be its own commit.

### Phase 1: `exchange` chart skeleton, `common` and registry

1. Copy `helmcharts/charts/common` into `helm/exchange/charts/common`, unchanged. Record the source commit in a `VENDORED.md` line or the chart README.
2. Copy `registry`. Change:
   - `image`: `ghcr.io` / `sunbird-rc/sunbird-rc-core` / `v2.1.0`. Leave values-default empty and fill it in `global-images.yaml`, as OAN intends.
   - `authenticationEnabled: false`. Remove the Keycloak and default-user Secret requirements; the chart already skips them when auth is off.
   - `database.host` and `user: registry`, with `passwordSecret` pointing at a Secret the umbrella renders from `global-secrets.yaml`. The role and password themselves come in Phase 2; until then this phase renders but can't run.
   - Schemas: keep `Participant` (what `sunbirdRegistry` reads). Drop `ProviderSchema` and `SchemaRegistry` unless the seed needs them (Phase 3).
   - `ingress.enabled: false` (registry is unauthenticated; see §6).
3. Umbrella `Chart.yaml` and `values.yaml` with `common` as a `file://` dependency of each subchart, as in OAN.

Checks:
- `helm dependency build helm/exchange`.
- `helm lint helm/exchange`.
- `helm template exchange helm/exchange -f helm/global-resources.yaml -f opentofu/aws/template/global-images.yaml -f opentofu/aws/template/global-values.yaml`.

**To confirm:**
- `database.host`: the in-cluster Postgres Service or the RDS host from `global-cloud-values.yaml` (`postgres.host` in common-services). Use the same source common-services uses.
- `sslMode`: OAN's default is `disable`; RDS may require TLS.

### Phase 2: Registry database in the shared Postgres (built 2026-12-04)

**As built:**
- Switch: new anchor `_exchange_enabled` (default `false`) in `global-values.yaml` drives `postgresBootstrap.registryRole.enabled`.
- With the switch off, common-services renders byte-identical to before.
- With it on, the bootstrap Job creates role `registry` and database `registry`, owned by that role. The database is created inside the role block, not through the `databases` list, so it follows the switch.
- The render fails with a clear message if the switch is on but `credentials.registryPassword` is empty.
- The password is one `random_id` feeding both `credentials.registryPassword` (common-services) and `secrets.exchangeRegistryPostgresPassword` (exchange).
- The registry's DB host comes from `global.dataPlatform`, like Keycloak's: `postgresHost` on RDS (already in `global-cloud-values.yaml`), else the in-cluster `postgresService`. No new generated key is needed. This matters for environments whose `global-cloud-values.yaml` is committed encrypted, like test-dev-cluster.
- The bootstrap Job runs only on RDS (`postgres.host` set). The legacy in-cluster Bitnami Postgres would not get the registry database; it's disabled everywhere.

**Existing environments, in order:**
1. Apply `random_passwords`.
2. `bash install.sh apply_tf_output_file`.
3. Set `_exchange_enabled: true`.
4. `deploy_common_services`.

**Risk:** `rds_force_ssl: true` on an environment would break the registry (`sslMode: disable`; Sunbird RC runs on Java 8).



The bootstrap Job creates only the roles aggregator, dpg, keycloak and the CM read-only role, and a database's owner must be one of them. So the registry needs its own role, following the `keycloakRole` pattern.

| File | Change |
|---|---|
| `opentofu/aws/modules/random_passwords/{main,variables,outputs}.tf` | `random_id.registry_postgres_password` (+ `_bytes` variable, output) |
| `opentofu/aws/modules/output-file/{variables,main}.tf` | Pass it through |
| `opentofu/aws/template/output-file/terragrunt.hcl` | Wire the dependency output (as for `keycloak_postgres_password`) |
| `opentofu/aws/modules/output-file/global-secrets.yaml.tfpl` | `credentials.registryPassword` (common-services) **and** the exchange chart's registry DB password key. One tofu value, two consumers. |
| `helm/common-services/values.yaml` | `postgresBootstrap.registryRole: {enabled: false, name: registry}`; databases entry `{name: registry, owner: registry, extensions: []}` behind the same flag |
| `helm/common-services/templates/postgres-bootstrap-job.yaml` | Create the role and set its password (`reg_pw`), like the keycloak block at lines 104–117 |

**Default off.** Existing environments don't change until they opt in, and the Job skips the role when the password is empty, as the `KC_PW:-` pattern does.

Check:
- `helm template common-services` with `postgresBootstrap.registryRole.enabled=true` renders the role SQL.
- `tofu validate` passes in both modules.

**To confirm:** Sunbird RC needs no Postgres extensions. OAN's CNPG bootstrap creates none for `registry`.

### Phase 3: Registry seed

Copy `registry-seed`. Change:
- `authenticationEnabled: false`.
- Seed only `Participant` node rows: this exchange plus admitted exchanges. Remove upstreams, bindings and schema-pack rows, which are OAN discovery data.
- The signing public key comes from the same ESO-created Secret as the adapter (Phase 4). The seed reads it back and fails if the registry holds a different key.

Hook or plain Job:
- OAN runs it as a separate re-runnable release.
- Inside the umbrella, a `post-install,post-upgrade` hook Job runs after the registry Deployment exists. Its `common.waitFor` init container waits for the registry `/health`.

**To confirm:**
- The `keyId`/`osid` step. OAN's seed prints the osid the adapter must be configured with, which makes bring-up two-step. If exchange-adapter F3 (match on `keyId`) lands first, this step goes away. Otherwise the plan needs a values field filled after the first install.
- Seed image `docker.io/python:3.13-slim` (DHI list, Phase 7).

### Phase 4: Adapter and its key Secret

1. Copy `openbao-secrets` as `externalsecrets`:
   - One `ExternalSecret` for `exchange-adapter-keys`, reading `bluedots/<env>/exchange-adapter-keys`.
   - Target namespace `exchange`, so no Reflector.
   - Gate it on `.Capabilities.APIVersions.Has "external-secrets.io/v1beta1"` so `helm template` in CI still renders.
2. Copy `adapter-service` as `adapter`:
   - Image `ghcr.io/blue-dots-economy/exchange-adapter`.
   - Key manager `simplekeymanager` reading `signingPrivateKey`, `signingPublicKey`, `encrPrivateKey` (and `encrPublicKey` if needed) from `exchange-adapter-keys`. This is the chart's existing `keys.existingSecret` path (`adapter-service/values.yaml` ~l.95–153).
   - Config: the exchange modules (`exchangeReceiver`, `exchangeCaller`) from exchange-adapter `config/exchange-adapter.yaml`, not OAN's Beckn role configs. The `role` value and the `_network-adapter.tpl` Beckn branches go or are bypassed.
   - Registry URL: the in-release registry Service.
   - Redis cache: the common-services Redis. **Confirm the Service name** (`platform-redis-master` vs `common-services-redis-master`).
   - `otelsetup`: leave `otlpEndpoint` empty, which makes it a no-op, until Phase 9.
3. Ingress (§6).

Blocked on (adapter repo, not this one):
- The exchange modules config (F5).
- A published image tag.

Until then, the chart can render against a placeholder tag but can't be deployed meaningfully.

### Phase 5: `external-secrets` and `openbao` releases (built 2026-12-03)

| Piece | Source | Notes |
|---|---|---|
| external-secrets | upstream 0.10.7, vendored as a directory | Installs CRDs |
| openbao-tls | OAN, ported | Needs cert-manager (common-services has it) |
| openbao | upstream 0.29.6 (OpenBao 2.6.3), vendored as a directory | Values from OAN `openbao.dev.yaml` / `openbao.prod.yaml`: static seal, TLS on, injector off, NetworkPolicy allowing the ESO namespace |
| openbao-cluster-secret-store | OAN, ported | Kubernetes auth, role `external-secrets`, read-only |

**Built as two releases**, so every name matches the OAN scripts and charts unchanged (pod `openbao-0`, container `openbao`, Service `openbao`, ESO ServiceAccount `external-secrets` in namespace `external-secrets`):
- `external-secrets` (namespace `external-secrets`) installs ESO and its CRDs.
- `openbao` (namespace `openbao`) installs the TLS certificate, OpenBao, and the `ClusterSecretStore`. The store can live here because ESO's CRD already exists from the release before. It allows ExternalSecrets from namespace `exchange` only.

**Found while building:**
- **`global.enabled` trap.** `<env>/global-values.yaml` sets `global.enabled` to the Campaign Manager switch (false by default). Globals reach every subchart, and the OpenBao chart uses `global.enabled` as its master switch, so with the real values files the StatefulSet silently didn't render. Fixed with an explicit `openbao.server.enabled: true`. Any future vendored chart that reads `global.enabled` has the same trap.
- **No `--wait` on first install.** OpenBao's readiness probe (`bao status`) fails until the store is initialised, which `openbao-configure.sh` does after install. `deploy_openbao` must create the unseal-key Secret, install without `--wait`, wait for the pod to be Running, run the configure script, then wait for Ready.
- The vendored upstream openbao chart omits its `examples/` and `grafana/` directories, which no template reads.

**OAN scripts (received 2026-12-03, from OAN `infra-automation/scripts/`).** How each maps here:

| OAN script | What it does | Here |
|---|---|---|
| `openbao-configure.sh` | Re-runnable. Init (root token + recovery keys written to a 0600 file **off the cluster**), KV v2 at `secret/`, Kubernetes auth, read-only policy + `external-secrets` role, `snapshot` role for backups, write policy + `openbao-operator` role (15-min tokens for people). | Port almost unchanged to `scripts/openbao/`. Change: path prefix `oan/<env>` → `bluedots/<env>`, policy names `oan-<env>-*` → `bluedots-<env>-*`. |
| `openbao-login.sh` | Prints a 15-minute operator token by minting a ServiceAccount token, so the root token stays break-glass only. | Port unchanged except the role-name prefix. |
| `manage-secrets.py` | `generate` / `push` / `pull` / `list` the environment's secrets. The working copy is a gitignored file; OpenBao is the source of truth. The bao CLI runs inside the pod via `kubectl exec`, with the token on stdin, never argv. Ed25519 signing and X25519 encryption keys are generated in the format the adapter decodes. | Port the store and CLI code unchanged. **Cut `build()` down to one entry, `exchange-adapter-keys`** (`subscriberId`, `keyId`, signing and encryption keypairs). Everything else in OAN's list (registry/keycloak/discovery DB passwords, ClickStack, Grafana, provider credentials) either comes from tofu here or doesn't exist. Working copy at `secrets/secrets-<env>.yaml` (add to `.gitignore`). Needs `pip install cryptography pyyaml`. |
| `resolve-key-ids.sh` | After the seed Job: reads the osid the registry assigned to each key from the Job log (`<role> keyId: <osid>`), writes it into the working copy, pushes, restarts the adapters. Refuses to overwrite a different osid. | Port, with seed namespace `exchange` and secret `exchange-adapter-keys`; the seed `adapters[].role` must be `exchange`. **Not needed if exchange-adapter F3 (match on `keyId`) lands**, because then the adapter's `keyId` can be chosen up front. |
| `install-services.sh` | OAN's deployer, through Argo CD. Its `bootstrap_openbao` does the bring-up order. | **Not ported**; Blue Dots deploys with `install.sh`. Its bring-up order becomes `install.sh` functions (Phase 6). |

**Ported 2026-12-04** to `scripts/openbao/`:
- `openbao-configure.sh`, `openbao-login.sh`: OAN logic unchanged; names `oan` → `bluedots`.
- `manage-secrets.py`: store code unchanged; `generate` produces only `exchange-adapter-keys` and needs `--subscriber-id`. The working copy is `opentofu/aws/<env>/openbao-secrets.yaml`, gitignored and 0600.
- `resolve-key-ids.sh`: namespace `exchange`; the seed role must be `exchange`.

Tested without a cluster:
- `bash -n` and `scripts/assert-shell.sh` pass.
- The generated Ed25519 pair signs and verifies; the X25519 pair matches.
- The keyId rewrite fills from PENDING, is a no-op on re-run, and refuses a different osid.

Not tested: anything that talks to OpenBao (needs a cluster).

Bring-up order, from `install-services.sh`:
1. Install the `secrets` release.
2. Unseal key: `openssl rand -out ~/openbao-<env>-unseal.key 32`, then create Secret `openbao/openbao-unseal-key` from it. The key file stays **off the cluster** (not in tofu, not in `global-secrets.yaml`). If the PVC has data but the Secret is gone, stop and ask for the file rather than generating a new key.
3. `openbao-configure.sh --env <env> --init-out ~/openbao-<env>-init.json`.
4. `manage-secrets.py generate`, then `push` with an operator token from `openbao-login.sh`.
5. Install `exchange` (registry + seed).
6. `resolve-key-ids.sh` (unless F3), which pushes the keyId and restarts the adapter.

**Names the scripts assume** (all overridable by flags/env):

| Assumption | OAN default |
|---|---|
| OpenBao pod | `openbao-0` |
| OpenBao container | `openbao` |
| OpenBao namespace | `openbao` |
| ESO ServiceAccount | `external-secrets` in namespace `external-secrets` |

The `secrets` release must produce those names, or `install.sh` must pass the flags. The simplest way is to name the OpenBao subchart's fullname `openbao`.

Decide per environment:
- Single pod (dev).
- 3-pod Raft (prod; needs 3 nodes because anti-affinity is required).

### Phase 6: `install.sh` (built 2026-12-04)

**As built** (`opentofu/aws/template/install.sh`):

New variables:
- `ESO_*`, `BAO_*`, `EX_*` (namespace, release, dir).
- `OPENBAO_POD`.
- `OPENBAO_UNSEAL_KEY_FILE`, default `~/openbao-<env>-unseal.key`.
- `OPENBAO_INIT_OUT`, default `~/openbao-<env>-init.json`.

New functions:

| Function | What it does |
|---|---|
| `_exchange_enabled` | Reads the `_exchange_enabled` anchor from `global-values.yaml` |
| `deploy_external_secrets` | Installs ESO, with `--wait` |
| `create_openbao_unseal_key` | Reuses the key file; generates a key only for a brand-new store; refuses if the PVC has data but key and Secret are gone |
| `deploy_openbao` | Installs **without** `--wait` → waits for Running → `configure_openbao` → waits for Ready |
| `configure_openbao` | Skips if the operator login works; runs `openbao-configure.sh` otherwise; fails clearly if initialised with no root token |
| `push_openbao_secrets` | Warns, not fails, when `openbao-secrets.yaml` doesn't exist yet |
| `deploy_exchange` | Installs exchange |
| `deploy_exchange_layer` | Runs the four in order |
| `destroy_exchange`, `destroy_openbao`, `destroy_external_secrets` | `destroy_openbao` keeps the namespace, so the PVC and unseal key survive |

Wiring:
- `deploy_all_services` runs the layer after signals, only when the switch is on.
- `cleanup_all_services` destroys the layer before signals.
- `lint` covers all three charts; `dry_run` covers them when enabled.

**Tested:**
- `bash -n`, `scripts/assert-shell.sh` and every chart's `helm lint`.
- With a fake `kubectl`:
  - the switch parsing;
  - all four unseal-key cases;
  - the three configure cases (already configured; initialised with no token; first-time init, which ran the real `openbao-configure.sh`);
  - the missing-keys warning.

**Not tested:** a real cluster.

**Pre-existing, not from this change:** `bash install.sh lint` stops at `scripts/assert-shell.sh` on macOS's bash 3.2 (no `mapfile`). CI's bash 5 is fine.



`opentofu/aws/template/install.sh`:
- Variables (l.113–140): `SECRETS_NS=openbao`, `SECRETS_REL=secrets`, `SECRETS_DIR`, `EX_NS=exchange`, `EX_REL=exchange`, `EX_DIR`.
- `create_namespaces` (l.277): add the two namespaces. Check whether `exchange` needs the `ghcr-pull` Secret, which depends on the adapter package's visibility.
- New `deploy_secrets`, `configure_openbao` (calls the ported script), `deploy_exchange`. Use the same `-f` layering as `deploy_signals`.
- `deploy_all_services` (l.653): insert in the deploy order from §3.
- `lint` and `dry_run` (~l.820–860): add both charts; update the "all 6 charts" comment.
- New `destroy_exchange` and `destroy_secrets` (as at l.713–770).
  - **`destroy_secrets` must warn.** Deleting OpenBao's PVC deletes every key.

The dispatcher calls functions by name, so it needs no edit.

Check:
- `bash -n install.sh`.
- `install.sh lint` locally.

### Phase 7: Values files and CI (built 2026-12-04)

**As built:**
- `ci.yml`: `external-secrets`, `openbao` and `exchange` added to all three chart loops.
  - Lint and template: `exchange` gets `global.existingSecret=ci-smoke`.
  - Render-all: the three render with the template env's `global-images.yaml` + `global-values.yaml`, as the real deploy does.
- `dhi-exempt-images.txt`: five upstream images, each with its reason (openbao 2.6.3, external-secrets 0.10.7, sunbird-rc-core v2.1.0, python 3.13-slim, busybox 1.37).
- `dhi-candidate-images.txt`: openbao, external-secrets and python added for evaluation.
- Pushing a change to `dhi-candidate-images.txt` triggers the read-only `dhi-list-tags` workflow.

**Tested** by running the helm job's own step scripts, extracted from `ci.yml`, locally:
- lint, template and render-all exit 0;
- the mirror check passes;
- the unhardened-image check flagged exactly the five new images before the exemptions and passes after them.

**Option, not done** (it's an image change): `dhi/busybox:1.38-alpine` is already mirrored and could replace `busybox:1.37` in the exchange chart.



- `opentofu/aws/template/global-images.yaml`: `exchange-adapter`, `exchange-registry`, `exchange-registry-seed`; OpenBao and ESO images under the `secrets` chart keys.
- `opentofu/aws/template/global-values.yaml`:
  - Exchange id (`participantId`).
  - Receiver host.
  - Admitted exchanges for the seed.
  - OpenBao mode (dev or HA).
- `helm/global-resources.yaml`: requests and limits for the adapter, registry, seed, OpenBao and ESO.
- `.github/workflows/ci.yml`: add `secrets` and `exchange` to the loops at l.55 (lint), l.85 (template) and l.158 (render-all). Add a `case` branch with any required placeholder `--set`s.
- `.github/dhi-exempt-images.txt` or `dhi-mirror-images.txt`: openbao, external-secrets, sunbird-rc-core, python (seed), each with a reason line. Any DHI equivalents need checking first.

Check: the CI steps run locally (lint, template, drift render) pass.

### Phase 8: Docs

- `helm/exchange/README.md`, `helm/secrets/README.md`.
- `helm/README.md`: the release table.
- `helm/CLAUDE.md`: exchange and secrets gotchas.
- The root `CLAUDE.md` deploy-order table (l.105).
- `docs/deployment_guide.md`: the OpenBao init step.

The develop PR gate needs a README or CLAUDE.md change and a `## Release Notes` section.

### Phase 9: Monitoring (deferred)

To be decided after checking. The adapter exports only OTLP/gRPC. The choice is between:
- Turning on this repo's vendored OTel collector (currently `otelcollector.enabled: false`) and routing to Prometheus, Jaeger and Loki.
- Porting OAN's ClickStack + Grafana.

## 5. Order and dependencies

| Phase | Can start now | Blocked by |
|---|---|---|
| 1 Chart skeleton + registry (port OAN charts first) | **Done** | |
| 2 Registry DB | **Done** | |
| 3 Seed | **Done** (render) | keyId/osid behaviour (exchange-adapter F3) |
| 4 Adapter + Secret | Render only | Exchange config (F5) and an image tag from exchange-adapter |
| 5 Secrets release | **Done** (charts + scripts) | |
| 6 install.sh | **Done** | |
| 7 Values + CI | **Done** | |
| 8 Docs | Last | |
| 9 Monitoring | Deferred | Decision |

## 6. Ingress

**Adapter.** Port OAN's per-route Ingress (`ingress.routes`).
- Routes: only `/exchange/v1/receiver/` and `/health`. The caller path is never exposed.
- Replace the Beckn-mount guard (`/publish`, `/consumer`) with one that fails the render if a route reaches the caller path.
- Add `ingressClassName: kong`, `konghq.com/protocols: https`, the https redirect, an HSTS `KongPlugin` and a rate-limit tier in `konghq.com/plugins`, per `helm/CLAUDE.md` l.197–213.

**Registry.** Port the template; it renders only when enabled.
- Default is off, and it should stay off. With auth off, anything that reaches it can change keys and statuses.
- Each exchange has its own registry, so nothing outside the cluster needs it.

## 7. How this is tested

There's no cluster access from this workstation yet, so verification here is limited to static checks:
- `helm dependency build`, `helm lint`, `helm template` with the env values files (as CI does).
- `tofu validate` for the password module changes.
- `bash -n` and `install.sh lint` for `install.sh`.
- `kubeconform` on the rendered output, if available.

**Status (2026-12-04):** static checks only. No cluster test has been run: there's no Blue Dots dev cluster access from this workstation, and the adapter has no image yet. The plan is to verify the whole layer, adapter included, on the dev cluster in one pass once the image exists. Until then these are **unverified at runtime**:
- OpenBao init and unseal;
- the External Secrets login;
- the registry connecting to RDS;
- the seed Job.

A real install needs a dev cluster. The installed result is accepted when:
1. OpenBao pods are Ready and unsealed; `ClusterSecretStore` status is `Valid`.
2. `ExternalSecret` `exchange-adapter-keys` is `SecretSynced`, and the Secret exists in `exchange`.
3. The registry is Ready, and `POST /api/v1/Participant/search` returns the seeded record with the expected public key.
4. The seed Job exits 0 and reports `already present` on a second run.
5. The adapter is Ready, and `/health` answers through the Kong ingress over https with an HSTS header.
6. A signed request from a second exchange is accepted, and a tampered one gets `AUT_SIGNATURE_INVALID`. This needs the adapter work from R1.1.

## 8. Risks

- **OpenBao data loss.** Destroying the `secrets` release, or its PVC, loses every key. `destroy_secrets` must warn, and OAN's prod values enable snapshots.
- **Unseal key.** With a static seal, anyone who can read `openbao-unseal-key` can unseal the store. It must stay out of `global-secrets.yaml` if that file is shared widely.
- **Append-only registry.** A participant seeded with a wrong key can't be corrected, only abandoned under a new id (OAN ADR-0005). The seed's render-time `fail` on missing values must be kept.
- **Sunbird RC v2.1.0 is untested by OAN.** OAN checked its 32 environment variables against v2.0.0. v2.1.0 adds W3C 2.0, OID4VC and CVE fixes; all of those are off here. Smoke-test before relying on it.
- **Vendored upstream charts** (openbao, external-secrets) add images that the DHI drift check will flag until they're listed.
