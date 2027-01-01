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
| `api.config.DEFAULT_AGGREGATORS` | `signals-overrides.yaml` | Who owns people who sign up on their own, per domain: `<network>/<domain>=<organisation id>:<coordinator id>`, comma-separated. Both are aggregator ids (`organisations.id`, `users.id`). Name a coordinator who can sign in. Empty leaves such people with no owner; a malformed entry stops the api from starting. | `""` |
| `api.config.VOICE_CLIENT_IDS` | `signals-overrides.yaml` | Voice bots on the older routes. The clients in `global.secrets.voiceClients` are added to it ([Voice bots](../keycloak/README.md#voice-bots)). | `""` |
| `api.config.VOICE_NUMBERS_MAX_PER_HOUR` | `signals-overrides.yaml` | Different callers one bot may call for in an hour on the voice routes. Set it above the busiest campaign. | `2000` |
| `api.config.VOICE_RATE_LIMIT_PER_MINUTE`, `.VOICE_NUMBERS_ALERT_PER_HOUR` | `signals-overrides.yaml` | Requests a minute for each bot, and the different callers an hour after which a warning is logged. | `120`, `500` |
| `api.config.VOICE_FENCE_MODE` | `signals-overrides.yaml` | Limits bots on the older routes: `off`, `log` or `enforce`. | `off` |
| `api.config.PEER_AUTH_MODE` | `signals-overrides.yaml` | `enforced` needs the same `INSTANCE_SHARED_SECRET` on peer environments. | `enforced` |
| `api.config.SUPPORT_EMAIL`, `.CONSENT_SUPPORT_EMAIL` | `global-values.yaml`, `signals-overrides.yaml` | Contact address, and the address put into consent text. | `""` |
| `api.config.PII_LOCATION_JITTER_MIN_METERS`, `.MAX_METERS` | `signals-overrides.yaml` | Location blur, 50 to 1000. Min must not exceed max. | `100`, `250` |
| `api.config.MARKERS_MAX_LIMIT` | `signals-overrides.yaml` | Most map listings per request. Keep it above `ui.runtimeConfig.VITE_MAP_MARKER_CAP`. | `25000` |
| `api.config.GEOCODING_COUNTRY`, `.PHONE_COUNTRIES`, `.MAP_PROVIDER` | `global-values.yaml` | Country, phone codes and map provider, from the matching anchors. | `""` |
| `api.config.VERIFICATION_DID_HOST`, `.VERIFICATION_DID_FETCH_BASE_URL` | `global-values.yaml` | DID host a verification record must carry (`_verification_did_host`), and an optional base URL for fetching `did.json` inside the cluster. | `""` |
| `api.opa.enabled` | `signals-overrides.yaml` | Runs an OPA sidecar that checks a forwarded coordinator's roles; gives the api `OPA_URL` and `OPA_TIMEOUT_MS`. See [OPA sidecar](#opa-sidecar). | `false` |
| `api.opa.bundle.serviceUrl`, `.resource` | `signals-overrides.yaml` | Where OPA fetches the Signals bundle: the aggregator api's in-cluster Service and the bundle path. | `http://aggregator-api.aggregator.svc.cluster.local:4000`, `/v1/opa/bundles/signals.tar.gz` |
| `api.opa.tokenUrl` | `signals-overrides.yaml` | Keycloak token endpoint for the sidecar; must be https. Empty uses the public Keycloak host. | `""` |
| `api.opa.resources` | `global-resources.yaml` | The sidecar's requests and limits. | `25m`/`48Mi`, `250m`/`128Mi` |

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
| `global.secrets.signals.googleMapsApiKey`, `.googleGeocodingApiKey`; `global.secrets.mappls.*` | Map keys, only for the chosen provider, as `VITE_MAP_PROVIDER_API_KEY` (ui) and `MAP_PROVIDER_API_KEY` (api). |

After pulling a change that adds a service API key, regenerate `secrets.yaml` before deploying, or the migrate Job fails.

### Network policy (`networkPolicy`)

| Key | What it is | Default |
|---|---|---|
| `networkPolicy.enabled` | Ingress-only policy for the Signals pods. | `false` |
| `networkPolicy.allowedFromNamespaces` | Keep `aggregator` and `common-services` listed, or you cut the aggregator and the Kong ingress off from Signals. | `common-services`, `monitoring`, `aggregator`, `bd-discover` |

## OPA sidecar

`api.opa.enabled` (off by default) runs OPA beside the Signals api. Signals asks it whether a forwarded coordinator's roles allow an action (signals-dpg#1022). OPA listens on `127.0.0.1:8181` only; the api gets `OPA_URL=http://127.0.0.1:8181` and `OPA_TIMEOUT_MS` (`api.opa.timeoutMs`, default `500`). The chart ships no policy: OPA polls one bundle (policy, role catalogue, org tree) from the aggregator api every 5 to 10 minutes, signing in with the api's own Keycloak client (`signals-api`, client credentials, using the existing api Secret). Decision logs are off.

Deploy in this order:

1. aggregator-dpg with the bundle endpoint (aggregator-dpg#1270).
2. Signals with `api.opa.enabled: true`.
3. `api.config.KEYCLOAK_FORWARDED_CLIENTS`. Signals refuses to start with it set and `OPA_URL` empty, so the chart refuses to render it with the sidecar off.

Until the bundle loads, OPA has no answer and Signals refuses forwarded calls with `503`; every other call is served. If the aggregator NetworkPolicy is on, keep `signals` in its `allowedFromNamespaces`. `api.opa.bundle.serviceUrl` assumes the aggregator release and namespace are both `aggregator`; change it if they are not.

OPA gets its token from Keycloak's **public** host by default, because OPA accepts only an https token URL and the in-cluster Keycloak address is http. A cluster that cannot reach its own public Keycloak host (some private clusters) must set `api.opa.tokenUrl` to an https token endpoint it can reach. The symptom when it cannot: forwarded calls get `503 PERMISSIONS_UNAVAILABLE` and the `opa` container logs `Bundle load failed` with a token request error.
