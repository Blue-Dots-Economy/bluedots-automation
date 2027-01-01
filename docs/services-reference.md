# Services configuration reference

How to configure the Helm releases for an instance. The instance folder (copied from `deploy/template/`) holds every file below; `deploy/deploy_services.sh` layers them onto each chart with `-f`, later files winning.

For the settings of one chart in depth, use that chart's README (links in [Per-release settings](#per-release-settings)).

## The instance files

| File | Holds | Edited by |
|---|---|---|
| `global-values.yaml` | Non-secret config shared by all releases: hosts, network, brand, SMTP, limits, app-config source | You |
| `global-images.yaml` | Image repository, tag and pull policy per image; `imagePullSecret.private` | You |
| `global-resources.yaml` | Replicas, autoscaling, disruption budgets, container requests and limits | You |
| `secrets.yaml` | Every secret. Empty values are filled by `bash generate_secrets.sh`; `UPDATE_THIS_VALUE` entries are typed by hand | Script + you |
| `cloud-values.yaml` | Signals hosts and origins, database host, S3 bucket, IAM role | Written by `bash provision_infra.sh aws` (`output-file`); fill by hand if the infra already exists |
| `<release>-overrides.yaml` | Settings of one release: ingress, providers, feature switches | You |
| `pinnacle-templates.yaml` | Optional Pinnacle SMS template rows (copy from `pinnacle-templates.example.yaml`) | You |
| `app-configs/` | Saved copy of the fetched app configs (see [app_configs](#app_configs)) | Script |

A release is deployed with `bash deploy_services.sh deploy_<release>`. The file order for each release is in its `deploy_*` function; in general it is chart defaults, `global-resources.yaml`, `global-images.yaml`, `global-values.yaml`, `<release>-overrides.yaml`, `cloud-values.yaml`, then `secrets.yaml`.

To change one value for one run only: `EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" bash deploy_services.sh deploy_signals`. Keys are subchart aliases.

## global-values.yaml

The anchors at the top (`_name: &name value`) are the settings to edit. The `global:` block and the chart keys below them reference the anchors, so change the anchor and not the references.

### Hosts

| Anchor | Meaning |
|---|---|
| `_signals_public_hosts` | List of hostnames the Signals UI and API are served on. Also copied into `cloud-values.yaml`, so re-run `bash provision_infra.sh aws output-file apply` after changing it. |
| `_signals_host_bindings` | `"<host>=<network>/<domain>;..."` when one release serves several portals. Empty means one host. Hosts must be in `_signals_public_hosts`. |
| `_signals_served_domains` | Domains the Signals instance serves, e.g. `blue_dot/provider,blue_dot/seeker`. |
| `_signals_ui_urls` | `"domain=<origin>/auth/login,..."` login pages the aggregator hands over to. Empty hides the "Already Registered" chooser. |
| `_aggregator_host` | Aggregator portal hostname. |
| `_grafana_host` | Grafana hostname. |
| `_auth_host` | Keycloak's own hostname, used as the token issuer. Empty shares `<aggregator_host>/auth`. Changing it logs everyone out. |
| `_campaign_manager_redirect_uris` | Campaign Manager OAuth callback URLs, comma-separated, matched exactly by Keycloak. Set it before `deploy_keycloak`, e.g. `https://<aggregator host>/campaign-manager/callback`: the deploy fails while it is empty, even when Campaign Manager is off. |

Point each hostname at the Kong load balancer once the services are deployed.

### Identity and region

| Anchor | Meaning |
|---|---|
| `_keycloak_realm` | Realm name shared by Keycloak, aggregator and signals. Changing it on a live instance logs everyone out. |
| `_network` | Network name, e.g. `blue_dot`. |
| `_brand` | Brand within the network; empty uses the network default. |
| `_sunbird_rc_url` | In-cluster address of the Sunbird RC identity service, used by the aggregator to create DIDs and sign verifications. Empty when profile verification is off. |
| `_verification_did_host` | Host built into every organisation's DID, shared by the aggregator and Signals. Choose it before the first DID is created; changing it later invalidates every DID and verification. |
| `_college_dataset` | Region of the college list served to both UIs (one region per instance). |
| `_geo_country` | ISO country code the geocoder and address search are limited to. Empty removes the limit. |
| `_phone_countries` | Allowed phone countries as `CODE:+dial`, e.g. `IN:+91`. |
| `_map_provider` | `google-maps` or `mappls`. |
| `_campaign_manager_instance_id` | Campaign Manager instance id. Never change once set. |

### Mail and contacts

| Anchor | Meaning |
|---|---|
| `_smtp_host`, `_smtp_port` | Outbound mail server. |
| `_smtp_user` | Mailbox and From address. The password is `global.secrets.smtp.password` in `secrets.yaml`. |
| `_smtp_from_display` | From display name. |
| `_aggregator_admin_emails` | Comma-separated admin addresses. |
| `support_email` | Support address shown in the apps and consent text. |

### Rate limits

| Anchor | Meaning |
|---|---|
| `_api_rate_limit_enabled` | Master switch for per-API limiting at Kong (default `false`). |
| `_api_rate_limit_per_minute` | Per-IP requests per minute for every API when enabled. |
| `_otp_rate_limit_enabled` | Per-IP limits on OTP endpoints (default `true`). |
| `_signals_otp_per_minute`, `_aggregator_otp_per_minute` | OTP requests per minute per IP. A real login needs about 1-3; too low locks out real users. |

### Other settings in the file

| Key | Meaning |
|---|---|
| `global.signalstack.actingOrgId` | The network's own Signals organisation id, used for campaigns sent by the network admin. Empty until signals is deployed; get it with `bash ../scripts/get-signalstack-org-id.sh` and redeploy the aggregator. |
| `global.signalstack.authMode` | `bearer` (default): the aggregator signs in to Signals with a Keycloak token for `global.signalstack.clientId` (default `aggregator-dpg`) and `global.secrets.keycloak.signalstackClientSecret`. `apikey`: the shared admin key, kept only to roll back. |
| `global.voiceBots`, `global.defaultVoiceBots` | Voice-bot numbers for the aggregator's two-option QR link. |
| `global.orgHierarchyEnabled` | Organisation hierarchy switch for the aggregator web and api. |
| `global.campaignExportExpiryDays`, `global.campaignDumpPrefix` | Campaign export settings. |
| `smtp` | Keycloak SMTP wiring from the anchors above. |
| `api.config`, `ui.runtimeConfig`, `web` | Signals api, Signals UI and aggregator web settings fed from the anchors. |
| `_exchange_enabled`, `_exchange_id`, `_exchange_name` | The exchange layer (`deploy_exchange_layer`, after search): on/off, the front door's public host (also this exchange's identity; fixed once peers admit it) and its display name. The switch also creates the registry database (common-services) and turns on the search release's `EXCHANGE_*` settings. First install: `helm/exchange/README.md`. |

### app_configs

Network schemas, consent text, email and SMS copy, college lists and the aggregator config come from other repositories.

| Key | Meaning |
|---|---|
| `app_configs.source` | `fetch` downloads the refs below on each deploy. `local` deploys the saved copy in `app-configs/`. |
| `schemas_repo`, `schemas_ref` | Repository and branch, tag or commit for schemas, consent and copy. |
| `aggregator_config_repo`, `_ref`, `_dir`, `_file` | Where `aggregator.config.yaml` comes from. |
| `aggregator_consent_repo`, `_ref`, `_dir` | Where the aggregator consent file comes from. |

Pin a tag or commit for production; a branch moves under the deployment. Fetch without deploying with `bash deploy_services.sh fetch_app_configs`.

With `source: local`, a deploy uses the saved copy as it is, so a file the deployment newly needs (such as aggregator's notification catalogue, `ns-catalogue.aggregator.json`) arrives only when you re-run `fetch_app_configs`; until then the deploy uses the old copy.

### Maps and geocoding keys

Keys go in `secrets.yaml`. A Google API key accepts only one kind of application restriction (HTTP referrers or IP addresses), so there are three:

| Key in `secrets.yaml` | Used by | Restrict to |
|---|---|---|
| `signals.googleMapsApiKey` | Signals UI map (browser) | API: Maps JavaScript. Referrers: `https://<each signals host>/*` |
| `aggregator.googleMapsApiKey` | Aggregator web (browser) | Same API. Referrers: the aggregator host. Keep it separate from the signals key. |
| `signals.googleGeocodingApiKey` | Signals api geocoding (server) | API: Geocoding. IP addresses: **both** NAT gateway Elastic IPs, since pods leave through either zone |

Set the same value in two places if you are not restricting a key yet. A cluster whose nodes sit in public subnets has no NAT gateway, so its outgoing IP changes when a node is replaced; restrict by referrer there.

For Mappls, set `_map_provider: "mappls"` and fill `mappls.webKey` (browser key, with the signals and aggregator hosts whitelisted) and `mappls.cloudKey` (server key with geocoding coordinates enabled). Both are only rendered when the provider is `mappls`. Signals gets the chosen provider's keys as `VITE_MAP_PROVIDER_API_KEY` and `MAP_PROVIDER_API_KEY`.

### New network or brand

The network, brand, consent text, email and SMS copy and the aggregator config are not in this repository; they are fetched from the repositories named in `app_configs` into `app-configs/` and mounted as ConfigMaps. To serve another network or brand:

1. In `global-values.yaml` set `_network`, `_brand` (empty for the standard skin), `_signals_served_domains` (for example `<network>/provider,<network>/seeker`) and `_college_dataset`.
2. In `signals-overrides.yaml` set `schemas.consentBrand` to the same value as `_brand` when the brand has its own consent file.
3. In `global-images.yaml` set the `keycloak.themesInit` tag to the theme built for that network and brand.
4. Make sure `<network>[/<brand>]/` exists in `schemas_repo` at `schemas_ref`, with `network.json`, `consent.json`, `brand.json`, the notification catalogues `ns-catalogue.json` (Signals) and `ns-catalogue.aggregator.json` (aggregator) and, optionally, `config.json` (feature settings such as profile verification; without it every feature stays off) and `locales/<lang>.json` for each language in `network.json`'s `languages.supported` (translated form and card text, signals-dpg#809; a missing file shows English, and the UI offers only the languages in `VITE_ENABLED_LANGUAGES`; `locales/consent.<lang>.json` beside the served `consent.json` translates the consent, terms and privacy text, signals-dpg#1277; all of a network's `locales/` files must stay under 1 MB together, or the fetch fails), and that `aggregator_config_*` points at that network's aggregator config.
5. Deploy `signals`, `notification-service` and `aggregator`. Signals pods restart on a config change; `deploy_aggregator` restarts the aggregator pods itself, because they read the config once at start.

## global-images.yaml

One entry per image with `repository`, `tag` and `pullPolicy`. For a private image set `imagePullSecret.private: true` and put `ghcr_username` and `ghcr_pat` (a `read:packages` token) in `secrets.yaml`; `create_image_pull_secret` then creates the pull secret in each namespace that exists. The secret name is the `_image_pull_secret` anchor.

## global-resources.yaml

Replica counts, HPA, PDB and container resources for every release. It is a per-instance copy of `deploy/template/global-resources.yaml`.

## secrets.yaml

Everything under `global.secrets`, plus Grafana's admin password and the `ghcr_*` login. Run `bash generate_secrets.sh` after copying the template: it fills every empty value with a random one and never replaces a value that is already set. Entries marked `UPDATE_THIS_VALUE` (SMTP, SMS vendor, map keys, Raya, Discord webhooks) are entered by hand; leave the ones for features you do not use. After a change, redeploy the releases that read it.

`global.secrets.voiceClients` lists the voice bots, one Keycloak client each; see [Voice bots](../helm/keycloak/README.md#voice-bots).

`global.secrets.postgres.registryPassword` and `global.secrets.apiKeys.exchangeAdapter` serve the exchange layer. They are generated on every instance; an instance whose `secrets.yaml` predates them needs both added as `""` before `generate_secrets.sh` runs.

## Per-release settings

Each release has `<release>-overrides.yaml` in the instance folder and a README that documents the chart's values.

| Release | Overrides file | What you set there | Chart README |
|---|---|---|---|
| `monitoring` | `monitoring-overrides.yaml` | Alert email and Discord switches, monitoring disk StorageClass | [helm/monitoring](../helm/monitoring/README.md) |
| `common-services` | `common-services-overrides.yaml` | `postgresql.enabled` (in-cluster Postgres when there is no RDS), `rdsRelay.enabled`, `minio.enabled` (self-hosted S3 when there is no managed object store) | [helm/common-services](../helm/common-services/README.md) |
| `keycloak` | `keycloak-overrides.yaml` | OTP delivery (`keycloak.smsProvider`, `otpEmailProvider`), Keycloak database role, ingress and TLS, SMTP flags | [helm/keycloak](../helm/keycloak/README.md) |
| `notification-service` | `notification-service-overrides.yaml` | `SMS_PROVIDER` (`msg91`, `pinnacle`, `muzztech`), SMTP security | [helm/notification-service](../helm/notification-service/README.md) |
| `signals` | `signals-overrides.yaml` | Ingress and TLS, signup mode, login channels, consent contact, map defaults, UI runtime settings | [helm/signals](../helm/signals/README.md) |
| `search` | `search-overrides.yaml` | Ingress and TLS for the search API | [helm/search](../helm/search/README.md) |
| `aggregator` | `aggregator-overrides.yaml` | Ingress and timeouts, owner self-add mode, RBAC mode | [helm/aggregator](../helm/aggregator/README.md) |
| `campaign-manager` | `campaign-manager-overrides.yaml` | Master switch (off by default), ingress host, the two sync jobs | [helm/campaign-manager](../helm/campaign-manager/README.md) |
| `s3-export` | `s3-export-overrides.yaml` | `s3-export.enabled` (off by default) | [helm/s3-export](../helm/s3-export/README.md) |
| `sunbird-rc` | `sunbird-rc-overrides.yaml` | `vault.enabled` and `identity-service.enabled` (off by default) | [helm/sunbird-rc](../helm/sunbird-rc/README.md) |
| `external-secrets` | `external-secrets-overrides.yaml` | Nothing instance-specific today (exchange layer only) | [helm/external-secrets](../helm/external-secrets/values.yaml) |
| `openbao` | `openbao-overrides.yaml` | Data and audit volume sizes and StorageClass (exchange layer only) | [helm/openbao](../helm/openbao/values.yaml) |
| `exchange` | `exchange-overrides.yaml` | Sync interval and page size (`global.exchange.crawler`), front door TLS, schema mappings served to peers | [helm/exchange](../helm/exchange/README.md) |

`deploy_services.sh` stops with an error if the template has an overrides file for a release and the instance does not.

## Changing a running instance

| Change | Edit | Then run |
|---|---|---|
| App setting | `global-values.yaml` or `<release>-overrides.yaml` | `deploy_<release>` for each release that uses it |
| Image tag | `global-images.yaml` | `deploy_<release>` |
| Secret | `secrets.yaml` | `deploy_<release>` for each release that reads it |
| Hostnames | `_signals_public_hosts`, `_aggregator_host`, `_grafana_host` | `bash provision_infra.sh aws output-file apply`, plus `bash provision_infra.sh aws storage apply` when `_aggregator_host` changed (S3 CORS). Then `deploy_keycloak deploy_signals deploy_search deploy_aggregator` (and `deploy_monitoring` for `_grafana_host`) |
| Infrastructure | `infra.yaml` | See [infra.yaml reference](infra-reference.md) |
| Realm setting (for example the sign-in languages, `supportedLocales`) | `helm/keycloak/charts/keycloak/files/realm.json`, for new instances | Keycloak imports the realm only when it does not exist yet, so an existing realm keeps its old value. Set it once by hand: Admin console → Realm settings → Localization (for languages: Internationalization on, supported locales en, hi, mr, kn, te, or, default en), or `kcadm.sh update realms/<realm> -s internationalizationEnabled=true -s 'supportedLocales=["en","hi","mr","kn","te","or"]' -s defaultLocale=en` |

Roll back a release with `helm -n <namespace> rollback <release> <revision>`, then restore the edited file so the next deploy does not reapply the change.
