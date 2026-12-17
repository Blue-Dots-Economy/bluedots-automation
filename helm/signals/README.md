# signals

Umbrella Helm chart (chart name `dpg`) for the Signals application. It deploys release `signals` into namespace `signals`. `helm list` shows `dpg` as the chart. It uses the shared Postgres, Redis, Kong ingress and Keycloak from `common-services`. It does not bundle any of them.

Two subcharts live under `charts/`:

| Subchart | Purpose |
|---|---|
| `api` | Fastify Signals API, on port 2742. Runs a migrate Job before every install and upgrade. |
| `ui` | Vite/React UI served by nginx. Serves each host in `global.publicHosts`. |

`notification-service` and `search` are separate releases with their own charts under `helm/`. The Signals api calls them by service name.

## Before you configure

- `common-services` and `keycloak` are deployed (shared Postgres and Redis, Kong, `letsencrypt-prod` issuer, the shared realm).
- DNS records for every Signals host pointing at the Kong load balancer.
- The instance folder exists (`deploy/<name>-cluster/`, copied from `deploy/template/`) with `cloud-values.yaml` filled in and `secrets.yaml` generated (`bash generate_secrets.sh`).
- `<instance>/signals-overrides.yaml` exists (copy it from `deploy/template/`; the deploy stops without it).
- If an image is private (`imagePullSecret.private: true` in `global-images.yaml`), `ghcr_username` / `ghcr_pat` are set in `secrets.yaml`. The deploy script creates the pull secret.
- After this deploy, run `scripts/get-signalstack-org-id.sh` from the repo root and set the result as `global.signalstack.actingOrgId` before deploying the aggregator.

## How to configure

Do not edit the chart's `values.yaml` or the subchart `values.yaml` files. Set values in the instance folder, then run from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_signals
```

The release is installed with these files, in this order (later wins):

1. `global-resources.yaml`
2. `global-images.yaml`
3. `global-values.yaml`
4. `signals-overrides.yaml`
5. `cloud-values.yaml`
6. `secrets.yaml`
7. `EXTRA_HELM_ARGS`, for example `EXTRA_HELM_ARGS="--set api.image.tag=<tag>"`.

Before installing, the script puts the app configs (network schemas, consent text, college lists) into the chart. They are fetched or reused as set in the `app_configs` block of `global-values.yaml` (`source: fetch` or `local`).

The api's migrate Job runs as a pre-install and pre-upgrade hook against the shared `dpg` database. It is safe to re-run.

Check the result:

```bash
kubectl -n signals get pods,svc,ingress
```

## Values to fill in

### Shared (`global`)

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `global.publicHosts` | `global-values.yaml` (`_signals_public_hosts`) | Every hostname this release serves. The ui and api ingresses both use it. | `[]` (falls back to `global.publicHost`) |
| `global.keycloakRealm` | `global-values.yaml` (`_keycloak_realm`) | Realm name. Must match the `keycloak` release and the aggregator. | none; the api fails to render without a realm |
| `global.keycloak.publicBaseUrl` | `global-values.yaml` | Keycloak's public URL, with `/auth`. Empty uses `https://<aggregator host>/auth`. | `""` |
| `global.keycloak.internalBaseUrl` | chart default | In-cluster Keycloak address used for keys and admin calls. | `http://keycloak-keycloak.common-services.svc.cluster.local:8080/auth` |
| `global.cloud.signals.publicHost` | `cloud-values.yaml` | First Signals host. Written by the infra step. The deploy fails if it is empty. | none |
| `global.cloud.signals.hostBindings`, `.allowedOrigins`, `.network` | `cloud-values.yaml` | Host routing, CORS origins and network. Written by the infra step. | none |

### `api`

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `api.image.tag` | `global-images.yaml` | Image tag. Keep it in step with `ui`. | none |
| `api.imagePullSecret.private` | `global-images.yaml` | `true` if the image is private. | `false` |
| `api.ingress.enabled`, `.className`, `.tlsSecret` | `signals-overrides.yaml` | Serve `/api` through Kong. | `true`, `kong`, `signals-ui-tls` (template) |
| `api.config.SERVED_DOMAINS` | `global-values.yaml` (`_signals_served_domains`) | The `<network>/<domain>` pairs this instance serves. | `blue_dot/provider,blue_dot/seeker` |
| `api.schemas.networks`, `.consentNetwork`, `.consentBrand` | `global-values.yaml` (`_network`), `signals-overrides.yaml` | Network schemas and consent copy delivered from `app-configs`. | `[]`, `""`, `""` |
| `api.config.SELF_SIGNUP_MODE` | `signals-overrides.yaml` | `gated` turns public self-signup off; `allowed` turns it on. | `gated` |
| `api.config.LOGIN_CHANNELS` | `signals-overrides.yaml` | OTP channels: `email`, `phone` or both. | `phone,email` |
| `api.config.PEER_AUTH_MODE` | `signals-overrides.yaml` | `enforced` needs the same `INSTANCE_SHARED_SECRET` on peer environments. | `enforced` |
| `api.config.SUPPORT_EMAIL`, `.CONSENT_SUPPORT_EMAIL` | `global-values.yaml`, `signals-overrides.yaml` | Contact address, and the address put into consent text. | `""` |
| `api.config.PII_LOCATION_JITTER_MIN_METERS`, `.MAX_METERS` | `signals-overrides.yaml` | Location blur, 50 to 1000. Min must not exceed max. | `100`, `250` |
| `api.config.MARKERS_MAX_LIMIT` | `signals-overrides.yaml` | Most map listings per request. Keep it above `ui.runtimeConfig.VITE_MAP_MARKER_CAP`. | `25000` |
| `api.config.GEOCODING_COUNTRY`, `.PHONE_COUNTRIES`, `.MAP_PROVIDER` | `global-values.yaml` | Country, phone codes and map provider, from the matching anchors. | `""` |
| `api.config.VERIFICATION_DID_HOST`, `.VERIFICATION_DID_FETCH_BASE_URL` | `global-values.yaml` | DID host a verification record must carry (`_verification_did_host`), and an optional base URL for fetching `did.json` inside the cluster. | `""` |

### `ui`

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `ui.image.tag` | `global-images.yaml` | Image tag. | none |
| `ui.ingress.enabled`, `.className`, `.tlsSecret`, `.clusterIssuer` | `signals-overrides.yaml` | Serve `/` with a `letsencrypt-prod` certificate. | `true`, `kong`, `signals-ui-tls`, `letsencrypt-prod` (template) |
| `ui.hostBindings` | `global-values.yaml` (`_signals_host_bindings`) | Maps each host to a `<network>/<domain>` for multi-domain routing, as `host=network/domain;...`. | `""` |
| `ui.blockedHosts` | `signals-overrides.yaml` | Hosts answered with `ui.blockedHostStatusCode` (default `410`) when retiring a domain. | `[]` |
| `ui.runtimeConfig.*` | `signals-overrides.yaml`, `global-values.yaml` | Browser settings written to `/config.js` at runtime, no rebuild. | see `charts/ui/values.yaml` |
| `ui.runtimeConfig.VITE_COLLEGE_DATASET` | `global-values.yaml` (`_college_dataset`) | `ka` or `up`. Also picks the one college list the chart ships. | `ka` |
| `ui.reference.enabled` | `signals-overrides.yaml` | Deliver the college list from a ConfigMap. `false` uses the lists in the UI image. | `true` |

Only one college list can ship per release: a ConfigMap is capped at 1 MiB, and the two lists together exceed it. The render fails with the byte count if a list outgrows `ui.reference.maxBytes`. To serve larger lists, host them elsewhere and set `ui.runtimeConfig.VITE_REFERENCE_BASE_URL` (that host must allow CORS).

### Kubernetes feature fields (`api`, `ui`)

Each field is set per subchart (`api.*` or `ui.*`) and is turned off with the value in the last column. Fields marked 1.34 or 1.35 render only on that Kubernetes version or later. Changing any of them rolls the pods once.

| Key | Where to set it | What it is | Default | Off |
|---|---|---|---|---|
| `<sub>.shutdown.preStopSleepSeconds` | `signals-overrides.yaml` | Seconds the container keeps serving after the pod starts to stop, so Kong and the Service drop it first (1.34). | `10` | `0` |
| `<sub>.shutdown.terminationGracePeriodSeconds` | `signals-overrides.yaml` | Pod grace period, rendered only with the sleep. Keep it larger than the sleep. | `40` | — |
| `<sub>.resizePolicy` | `signals-overrides.yaml` | In-place resize: CPU without a restart, memory with a container restart (1.35). | cpu `NotRequired`, memory `RestartContainer` | `[]` |
| `<sub>.podSecurityContext.seccompProfile` | `signals-overrides.yaml` | Pod seccomp profile. Also applies to the api migrate Job. | `{type: RuntimeDefault}` | `null` |
| `api.jobs.podReplacementPolicy` | `signals-overrides.yaml` | The migrate Job starts a new pod only after the old one has fully stopped (1.34). | `Failed` | `""` |
| `api.service.trafficDistribution` | `signals-overrides.yaml` | Prefer api pods in the caller's zone. No effect on a single-zone instance (1.34). | `PreferSameZone` | `""` |

### Secrets (`secrets.yaml`)

These are read from `global.secrets.*`. If the Postgres or Redis password is empty, the shared Secrets `dpg-postgres` and `dpg-redis` are skipped.

| Key | What it is |
|---|---|
| `global.secrets.postgres.signalsPassword` | Password of the `dpg` database login. |
| `global.secrets.redis.password` | Shared Redis password. |
| `global.secrets.signals.authSecret`, `.piiKey`, `.instanceSharedSecret` | Signing key, PII key and the secret shared with peer environments. |
| `global.secrets.signals.verificationHashKey` | Key for the hashes that tell whether a verified profile was edited. Never change it: every Verified profile would go back to Pending. |
| `global.secrets.apiKeys.signalstackAdmin`, `.signalsSearch`, `.rayaVoiceBot` | Service API keys. Only their hashes reach the database. |
| `global.secrets.keycloak.signalsApiClientSecret` | The api's Keycloak client secret. It must be the same value the `keycloak` release uses. |
| `global.secrets.signals.googleMapsApiKey`, `.googleGeocodingApiKey`; `global.secrets.mappls.*` | Map keys, only for the chosen provider. |

After pulling a change that adds a service API key, regenerate `secrets.yaml` before deploying, or the migrate Job fails.

### Network policy (`networkPolicy`)

| Key | What it is | Default |
|---|---|---|
| `networkPolicy.enabled` | Ingress-only policy for the Signals pods. | `false` |
| `networkPolicy.allowedFromNamespaces` | Keep `aggregator` and `common-services` listed, or you cut the aggregator and the Kong ingress off from Signals. | `common-services`, `monitoring`, `aggregator`, `bd-discover` |
