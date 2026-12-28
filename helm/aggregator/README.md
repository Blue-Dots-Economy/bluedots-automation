# aggregator

Umbrella Helm chart (`aggregator-dpg`) for the Blue Dots Aggregator portal. It deploys release `aggregator` into namespace `aggregator`. It uses the shared Postgres, Redis, Kong ingress and Keycloak from `common-services`. It does not bundle any of them.

Three subcharts live under `charts/`:

| Subchart | Purpose |
|---|---|
| `web` | Next.js web app (server-side OIDC login). Served at `/`. |
| `api` (alias `aggregator-api`) | Fastify API. Served at `/backend/` (prefix stripped). |
| `worker` | Background job worker. |

Keycloak is not part of this chart. It is the separate `keycloak` release in the `common-services` namespace (`helm/keycloak`). This chart only needs the realm name and the public host to reach it.

## Before you configure

- `common-services` and `keycloak` are deployed (Kong, `letsencrypt-prod` issuer, shared Postgres and Redis).
- `signals` is deployed, so its migrate Job has created the `network_service` organisation. Get its id, then set `global.signalstack.actingOrgId` (see below). Without it, campaigns sent by the network admin fail.
- A DNS record for the aggregator host pointing at the Kong load balancer.
- The instance folder exists (`deploy/<name>-cluster/`, copied from `deploy/template/`) with `cloud-values.yaml` filled in and `secrets.yaml` generated (`bash generate_secrets.sh`).
- `<instance>/aggregator-overrides.yaml` exists (copy it from `deploy/template/`; the deploy stops without it).
- If an image is private (`imagePullSecret.private: true` in `global-images.yaml`), `ghcr_username` / `ghcr_pat` are set in `secrets.yaml`. The deploy script creates the pull secret.

## How to configure

Do not edit the chart's `values.yaml` or the subchart `values.yaml` files. Set values in the instance folder, then run from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_aggregator
```

The release is installed with these files, in this order (later wins):

1. `global-resources.yaml`
2. `global-images.yaml`
3. `global-values.yaml`
4. `aggregator-overrides.yaml`
5. `cloud-values.yaml`
6. `secrets.yaml`
7. `--set global.networkSource.repo` / `.ref`: the schemas repo and the commit recorded in `app-configs/SOURCE` (`app_configs.schemas_ref` resolved at fetch time), then `EXTRA_HELM_ARGS`.

Before installing, the script fetches the app configs (network schema, consent text, `aggregator.config.yaml`) as set in the `app_configs` block of `global-values.yaml`. After installing, it restarts `aggregator-api`, `aggregator-worker` and `aggregator-web`, because config files are mounted with `subPath` and do not hot-update.

For a one-off image tag: `EXTRA_HELM_ARGS="--set aggregator-api.image.tag=<tag>" bash deploy_services.sh deploy_aggregator`.

Check the result:

```bash
kubectl -n aggregator get pods,svc,ingress
kubectl -n aggregator get certificate    # READY=True once the certificate is issued
```

## Values to fill in

### Shared (`global`)

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `global.publicHost` | `global-values.yaml` (`_aggregator_host`) | Public host for the ingress, the Keycloak issuer and email links. | `purpledots.servehalflife.com` |
| `global.keycloakRealm` | `global-values.yaml` (`_keycloak_realm`) | Realm name. Must match the `keycloak` release and Signals. | `aggregator` |
| `global.aggregatorNetwork` | `global-values.yaml` (`_network`) | Active network. Selects the config and theme. | `purple_dot` |
| `global.aggregatorBrand` | `global-values.yaml` (`_brand`) | Brand skin over the network. Empty means the standard dots. | `''` |
| `global.signalstack.actingOrgId` | `global-values.yaml`, after Signals is deployed | Id of the `network_service` organisation seeded by Signals. Used by the api and worker for campaigns sent by the network admin. | `''` |
| `global.signalstack.authMode` | `global-values.yaml` | How the api and worker sign in to Signals: `bearer` (a Keycloak service token) or `apikey` (the shared admin key, kept only to roll back). | `bearer` |
| `global.signalstack.clientId` | `global-values.yaml` | Keycloak client for `bearer`. It must match the Signals service organisation's slug and be listed in the Signals api's `KEYCLOAK_SERVICE_CLIENT_IDS`. | `aggregator-dpg` |
| `global.s3.bucket`, `.region` | `cloud-values.yaml` | App bucket for bulk uploads and exports. Written by the infra step. | `aggregator-bulk-uploads`, `ap-south-1` |
| `global.phoneCountries` | `global-values.yaml` (`_phone_countries`) | Phone countries the api and worker accept, such as `IN:+91,GB:+44`. | `''` (India only) |
| `global.credentialService`, `global.sunbirdRc.url`, `.didHost` | `global-values.yaml` (`_sunbird_rc_url`, `_verification_did_host`) | Credential service for profile verification and its Sunbird RC address and DID host. The api and worker refuse to start when verification is on and these are missing. | `''` |
| `global.campaignExportExpiryDays` | `global-values.yaml` | Days campaign exports are kept. | `1` |
| `global.campaignDumpInstanceId`, `.campaignDumpPrefix` | `global-values.yaml` | Must match the s3-export instance id and `s3.prefix`. | `''` |
| `global.hostAliases` | `aggregator-overrides.yaml` | Maps the public host to the ingress IP if the pods cannot reach Keycloak through the public host. | `[]` |
| `global.existingSecret` | `aggregator-overrides.yaml` | Use a Secret you created instead of the chart's `<release>-secrets`. It must carry every key in the chart Secret. | `''` |

Get the acting org id from the repo root:

```bash
ORG_ID=$(scripts/get-signalstack-org-id.sh)
```

Browsers and the web app must see the same issuer URL. Set `global.hostAliases` only if server-side discovery cannot reach Keycloak through the public host.

### `aggregator-api`

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `aggregator-api.ingress.enabled`, `.className` | `aggregator-overrides.yaml` | Expose `/backend/` through Kong. | `true`, `kong` (template) |
| `aggregator-api.ownerSelfAddMode` | `aggregator-overrides.yaml` | How organisation owners add their own team: `owner`, `auto` or `off`. | `auto` |
| `aggregator-api.adminEmails` | `global-values.yaml` | Admin email list. | `admin@bluedots.local` |
| `aggregator-api.supportEmail` | `global-values.yaml` | Support address shown to users. | `''` |
| `aggregator-api.rbac.mode` | `aggregator-overrides.yaml` | `off`, `log` or `enforce`. `log` and `enforce` add the Envoy and OPA sidecars. They need an api image with aggregator-dpg #910 and Kubernetes 1.32 or later. | `off` |
| `aggregator-api.campaignDumpFiles` | `aggregator-overrides.yaml` | Tables `/v1/campaign/dump` serves. Each must exist in the s3-export manifest. | `user,items,item_actions,aggregators,registration_links` |

### `web`

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `web.ingress.enabled`, `.className`, `.clusterIssuer` | `aggregator-overrides.yaml` | Serve `/` through Kong with a `letsencrypt-prod` certificate. | `true`, `kong`, `letsencrypt-prod` (template) |
| `web.collegeDataset` | `global-values.yaml` (`_college_dataset`) | College list for the reference picker: `ka` or `up`. | `ka` |
| `web.geoCountry` | `global-values.yaml` (`_geo_country`) | Country for address search. Empty means no restriction. | `""` |
| `web.mapProvider` | `global-values.yaml` (`_map_provider`) | `leaflet`, `google-maps` or `mappls`. | `""` |

### Mail (`mail`)

The aggregator only sends through an external relay. There is no in-cluster mail.

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `mail.provider` | `aggregator-overrides.yaml` | `smtp`, or `ses` (needs the app IAM role in `cloud-values.yaml`). | `smtp` |
| `mail.smtp.host`, `.port`, `.from`, `.fromDisplay` | `global-values.yaml` (`_smtp_*` anchors) | The relay and the sender. | `smtp.gmail.com`, `587` |
| `mail.smtp.secure`, `.starttls`, `.auth` | `aggregator-overrides.yaml` | Transport mode. | `false`, `true`, `true` |
| `aggregator-api.emailTransport`, `worker.emailTransport` | `aggregator-overrides.yaml` | How each sends email: `mailer` (the settings above) or `ns` (through notification-service). Set separately for the api and the worker. Switch to `ns` only once notification-service holds the aggregator's templates. | `mailer` |
| `global.notificationService.url`, `.clientId` | `global-values.yaml` | notification-service address and the Keycloak client the api and worker get its token from. Used only with `ns`. | `http://notification-service.bd-notifications.svc.cluster.local:3000`, `aggregator-notify` |

### Secrets (`secrets.yaml`)

These are read from `global.secrets.*`. An empty value or a `change-me` value fails the render.

| Key | What it is |
|---|---|
| `global.secrets.postgres.aggregatorPassword` | Password of the `aggregator` database login. |
| `global.secrets.redis.password` | Shared Redis password. |
| `global.secrets.keycloak.adminClientSecret`, `.oidcClientSecret` | The aggregator's Keycloak client secrets. They must be the same values the `keycloak` release uses. |
| `global.secrets.aggregator.approvalTokenSecret`, `.sessionKey` | Signing keys for approval links and web sessions. |
| `global.secrets.smtp.user`, `.password` | Relay login. |
| `global.secrets.keycloak.signalstackClientSecret` | Secret of the `aggregator-dpg` Keycloak client. Required when `global.signalstack.authMode` is `bearer`; the `keycloak` release renders the same value into the realm. |
| `global.secrets.keycloak.aggregatorNotifySecret` | Secret of the `aggregator-notify` Keycloak client, used only when `emailTransport` is `ns`. Not checked here: empty leaves `ns` without a token. The `keycloak` release requires it and renders the same value into the realm. |
| `global.secrets.apiKeys.signalstackAdmin` | Shared admin key for Signals, used only when `global.signalstack.authMode` is `apikey`. |
| `global.secrets.raya.apiKey` | Raya voice key. Empty or `UPDATE_THIS_VALUE` leaves the key out, so voice jobs fail at dispatch while the worker still starts. |

### Network policy (`networkPolicy`)

| Key | What it is | Default |
|---|---|---|
| `networkPolicy.enabled` | Ingress-only policy for the aggregator pods. | `false` |
| `networkPolicy.allowedFromNamespaces` | Keep `common-services` listed, or Kong can no longer reach the portal. Keep `signals` listed while Signals' OPA sidecar polls the api's bundle. | `common-services`, `monitoring`, `signals` |

The chart's own `cert-manager.enabled` stays `false`: `common-services` owns the issuer.
