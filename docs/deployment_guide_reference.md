# Deployment Guide — Reference: New Network / Brand / Instance

**This is a reference companion to [deployment_guide.md](deployment_guide.md),
not a standalone runbook.** deployment_guide.md tells you **how to run each
step** (the commands, in order); this file tells you **which extra values to
set, and where**, for the two things it doesn't cover in depth: launching a
**new environment** and launching a **new network / brand** on top of one.
Read [CLAUDE.md](../CLAUDE.md) once for the architecture (charts, deploy order,
values-file model, Kong ingress) before starting.

> **Two axes of "new".** A launch is usually both at once, but they are separate:
> - **New environment** — its own AWS infra + `opentofu/aws/<env>/` overlay +
>   per-deployment git branch (§A). Provisioning and deploying it is
>   [deployment_guide.md Part A](deployment_guide.md#part-a--deploy-a-new-instance)
>   end to end — §D–§F below only add the values specific to naming a new
>   network/brand into that flow.
> - **New network / brand** — signals config: `network.json`, consent, brand
>   skin (§B–§C). A network can be reused across environments.

For tool prerequisites, see
[deployment_guide.md → A1](deployment_guide.md#a1-prerequisites). Additionally
for a new network/brand you need:

- The **canonical config source** in the unified schemas repo
  `Blue-Dots-Economy/bluedots-schemas` for the network you're
  deploying: `<network>/{network,brand,consent}.json` (+ per-brand
  `<network>/<brand>/{brand,consent}.json`), with underscore dir names
  (e.g. `blue_dot`, `orange_dot`, `upsdm`).

> The knowledge in this reference used to be scattered across `install.sh`
> comments, `CLAUDE.md`, `README.md`, and chart `values.yaml` comments — this is
> the consolidated version. When in doubt, the code + deployment_guide.md win.

---

## §A — Name the instance and cut its branch

1. **Cut a per-deployment branch from `main`** (never deploy a customer env from
   a trunk branch): `git switch main && git pull && git switch -c <deployment>`
   (e.g. `purple-dots-prod`). The branch carries only that deployment's config:
   its `opentofu/aws/<env>/` dir, network JSON, image tags, and hosts.
2. **Create the environment overlay**: `cp -R opentofu/aws/template opentofu/aws/<env>`.
   The env name is the directory basename, read by `install.sh`.
3. **Set the identity anchors** in `opentofu/aws/<env>/global-values.yaml`
   (edit the **anchor block at the top only** — everything under `global:`
   references it):

   | Anchor | Meaning | Constraint |
   |--------|---------|------------|
   | `_building_block` | AWS resource-name prefix (e.g. `purple-dots`) | — |
   | `_environment` | env id (e.g. `dev`, `prod`) | ≤9 lowercase alphanumerics |
   | `_cloud_storage_region` | AWS region | e.g. `ap-south-1` |

   `_building_block` + `_environment` + `_cloud_storage_region` name the tofu
   remote-state bucket (`${building_block}-${environment}-${ACCOUNT_ID}-tfstate`).

---

## §B — Network definition (`network.json`)

The API image is **network-agnostic**; the network is supplied at runtime via a
ConfigMap. To serve network `<net>`:

1. **Place the network file** at
   `helm/signals/charts/api/files/networks/<net>.json`. It is fetched fresh each
   deploy by `scripts/fetch-configs.sh` from canonical
   `bluedots-schemas/<net>/network.json` — do **not** hand-edit. It
   defines `domains[]`, each domain's `item_schemas.*.required[]`, `instances[]`,
   `actions{}`, and `dashboard_buckets{}`.
   > `consent_text` is intentionally **not** in the deployed `network.json` —
   > consent is served separately (§C).
2. **Register it** in `helm/signals/values.yaml` under `api.schemas.networks:`
   (list every network that must be mounted, including the served one and any
   cross-network peers).
3. **Select the served network** in `global-values.yaml` (via the chart's
   `api.config`):
   - `SERVED_DOMAINS: "<net>/seeker,<net>/provider"`
   - `NETWORK_CONFIG_SOURCE: local`
   - `NETWORK_CONFIG_LOCAL_FILE: "/app/schemas/<net>.json"`
   - `NETWORK_CONFIG_URLS: ""` (local mode skips cross-network fetches)
   - Anchor `_network` = `<net>`, `_signals_served_domains` = the same
     `<net>/provider,<net>/seeker`.

The `schemas-configmap.yaml` mounts these under `/app/schemas`; the deployment
carries a `checksum/schemas` annotation so pods roll when the files change.

---

## §C — Brand assets + Terms & policies

**Brand** is a UI/config *skin* over the network (`_brand` over `_network`, e.g.
`upsdm` over `blue_dot`, `onetac` over `orange_dot`). It does **not** change the
network identity.

1. **UI skin** — `global-values.yaml` anchor `_brand`; the signals UI reads
   `ui.VITE_NETWORK_NAME` (= `<net>`) and `ui.VITE_BRAND_NAME` (= `<brand>`,
   empty for the standard skin).
2. **Aggregator portal theme** — set the **keycloak theme tag** in
   `opentofu/aws/<env>/global-images.yaml` (e.g. `<net>-<brand>-develop`). This
   is the one clearly brand-specific image knob (blue→`blue_dot-upsdm-*`,
   orange→`orange_dot-onetac-*`).
3. **Brand assets** — logos/colours/typography come from canonical
   `bluedots-schemas/<net>/brand.json` (or `<net>/<brand>/brand.json`)
   and are shipped with the UI image's brand assets; confirm the UI build carries
   `<net>`/`<brand>` assets.

**Terms & policies (consent)** are ConfigMap-delivered, not baked into the
image, so they change with a file edit + rollout. The consent files below are
fetched fresh each deploy by `scripts/fetch-configs.sh` from canonical
`bluedots-schemas/<net>[/<brand>]/consent.json`:

4. **Signals consent** — source file
   `helm/signals/charts/api/files/consent/<net>.json` (terms / privacy /
   profile_creation + per-action consent text, versioned). Select it with
   `api.schemas.consentNetwork: <net>` and `CONSENT_CONFIG_SOURCE: local`
   (both in values). For a brand whose consent differs, add the **partial**
   override `helm/signals/charts/api/files/consent/<net>.<brand>.json` and set
   `api.schemas.consentBrand: <brand>` (must match `VITE_BRAND_NAME`) — the api
   deep-merges the brand partial over the network default, so **both files must
   exist**. A missing consent file fails the template render.
5. **Aggregator consent** — `helm/aggregator/files/consent/consent.json` (a
   FULL document; one network+brand per deploy).
6. After any consent change: `kubectl -n signals rollout restart deploy/signals-api`
   (consent is cached in-process; aggregator web+api need a restart too — subPath
   mounts don't hot-update).

---

## §D — Domains, TLS, auth channels, limits

Set in `opentofu/aws/<env>/global-values.yaml` (anchors) unless noted.

- **Public hosts** — `_signals_public_hosts` (seeker / provider / UI hostnames),
  `_aggregator_host`, `_grafana_host`. After the cluster is up, point DNS
  (A/CNAME) at the **Kong proxy** LoadBalancer:
  `kubectl -n common-services get svc common-services-kong-proxy`.
- **TLS** — cert-manager issues per-ingress certs via the `letsencrypt-prod`
  ClusterIssuer; `deploy_all_services` ends with `fix_acme_issuer_uri` (works
  around a cert-manager v1.20.2 bug — see CLAUDE.md).
- **Ingress** — Kong is the committed default (`kong.enabled: true`,
  `ingress-nginx.enabled: false`); rate limiting via `KongClusterPlugin` tiers
  (`rl-auth`/`rl-api`/`rl-public`). Toggle with `_api_rate_limit_enabled` /
  `_api_rate_limit_per_minute`.
- **Auth channels** — every hand-entered secret below lives in the env's
  gitignored **`secrets.yaml`**: `cp secrets.example.yaml secrets.yaml` once per
  env, then fill it in. Tofu reads that file on every apply and templates it into
  `global-secrets.yaml`, so re-running `apply_tf_output_file` **keeps** your
  values — nothing to re-enter. Edit `secrets.yaml`, never `global-secrets.yaml`.
  - **SMS OTP (MSG91)** — `msg91_auth_key` and `msg91_template_id`. One key
    each, fanned out to both consumers (notification-service `MSG91_AUTH_KEY`/
    `SMS_LOGIN_OTP_TEMPLATE_ID`, aggregator `secrets.msg91AuthKey`/
    `keycloak.msg91TemplateId`), so the copies can't drift.
  - **Email (SMTP)** — non-secret anchors `_smtp_host/_port/_user/_from_display`
    stay in `global-values.yaml`; the password is `smtp_password` in
    `secrets.yaml` (Gmail App Password if using `smtp.gmail.com`), rendered into
    all three consumers: notification-service `GMAIL_PASS`, aggregator
    `secrets.smtpPassword`, monitoring `alerting.email.smtpAuthPassword`.
    notification-service sends as `_smtp_from_display <_smtp_user>`
    (`EMAIL_FROM_NAME` / `EMAIL_FROM_ADDRESS`); a cluster can set its own
    `notification-service.config.EMAIL_FROM_NAME` in `global-values.yaml`.
  - **Alerting (monitoring)** — `discord_critical_webhook` /
    `discord_warning_webhook` / `discord_info_webhook` in `secrets.yaml`; the
    on/off toggles (`alerting.email.enabled`, `alerting.discord.enabled`) and
    recipient (`alerting.email.to`) stay in `global-values.yaml`.
  - `AUTH_SECRET` and the DB/Redis passwords are **generated** by
    `random_passwords` into `global-secrets.yaml` (do not hand-set).
  - Leaving a key as `UPDATE_THIS_VALUE` is fine for anything this deployment
    doesn't use (MSG91 with SMS off, Discord when alerting is email-only) — it
    renders through and only matters to the service that reads it.
    See [deployment_guide.md → A4](deployment_guide.md#a4-fill-in-secretsyaml).
  - **Per-IP OTP rate limiting** — on by default (`_otp_rate_limit_enabled`),
    with `_signals_otp_per_minute` (5) / `_aggregator_otp_per_minute` (20)
    guarding the OTP login endpoints. The signals limit goes inert once a
    signals release containing signals-dpg#757 is deployed (its endpoint is
    removed with better-auth); until then it is live. See `helm/CLAUDE.md → Per-IP OTP-abuse
    rate limiting`; tightening these too far can lock out legitimate logins.
- **Fetch / data limits (signals api config):** `ALLOW_EXTRA_SCHEMA_DATA`
  (`"false"` = reject unknown fields) is set in the chart values. `BULK_MAX_ITEMS`
  (bulk-upload cap) is a supported api env var but not surfaced in the chart
  today — add it under `api.config` only if you need to override the app default.
  `MARKERS_MAX_LIMIT` (default 25000, max 100000, set in the template's
  `api.config`) is the most map listings one request returns; larger requests
  are capped, not rejected. Keep it above `VITE_MAP_MARKER_CAP`.
- **Map listings (signals ui runtimeConfig):** `VITE_MAP_MARKER_CAP` is the most
  listings fetched per domain for one map view, at every zoom (template 24999,
  app default 10000). It replaces `VITE_MAP_MARKER_CAP_CLUSTERED`,
  `VITE_MAP_MARKER_CAP_INDIVIDUAL` and `VITE_MAP_CLUSTER_DISABLE_ZOOM`, which
  signals-dpg#892 and later no longer read. `VITE_MAP_CLUSTER_RADIUS_PX` (default
  80) is how close, in screen pixels, listings must be to merge into one bubble.
- **Geocoding / maps** — **two** keys in `secrets.yaml`, because a Google API key
  accepts only one application restriction (HTTP referrers *or* IP addresses):
  - `google_maps_api_key` → `ui.runtimeConfig.VITE_GOOGLE_MAPS_API_KEY`
  - `aggregator_google_maps_api_key` → aggregator `web.googleMapsApiKey` (the web pod's `GOOGLE_MAPS_API_KEY`). A **separate** browser key from the signals one — referrer restrictions are per-origin, and the aggregator is a different host. Restrict it to the aggregator public host and allow **Maps JavaScript API + Places API (New)**.
    (browser). Google Cloud Console: API restriction *Maps JavaScript API*,
    application restriction *HTTP referrers* = `https://<each signals host>/*`.
  - `google_geocoding_api_key` → `api.secrets.data.GOOGLE_GEOCODING_API_KEY`
    (server). API restriction *Geocoding API*, application restriction
    *IP addresses* = the env's NAT gateway Elastic IPs — **both** of them, since
    pods egress via either AZ (`cd network && terragrunt output nat_gateway_public_ips`).

  Set both to the same key value if you're not restricting them yet. Note that
  clusters whose nodes run in **public** subnets have no NAT gateway, so their
  egress is the node's own auto-assigned public IP, which changes on node
  replacement — prefer referrer restriction there, or give them a fixed egress.
  `PHOTON_URL` defaults to the public Photon.
- **Mappls (MapmyIndia)** — set `_map_provider: "mappls"` in `global-values.yaml`, plus two keys in `secrets.yaml` (signals-dpg#954):
  - `mappls_web_key` → signals `ui.mapplsWebKey` (`VITE_MAP_PROVIDER_API_KEY`) and
    aggregator `web.mapplsWebKey` (`MAPPLS_WEB_KEY`). Browser key for the map, the
    search plugin and a picked place's point (`getPinDetails`); Mappls must enable
    coordinates on it. Whitelist the signals and aggregator hosts.
  - `mappls_cloud_key` → signals `api.mapplsCloudKey` (`MAP_PROVIDER_API_KEY`, in a
    Secret). Server key with geocoding coordinates enabled, for typed addresses.

  Both are rendered only when the provider is `mappls`, so a Google deployment is
  unaffected. Optional aggregator setting: `web.mapplsSearchTimeoutMs` (default 8000).

  An existing `global-values.yaml` that predates the `_map_provider` anchor must
  also reference it in three places, or adding the anchor changes nothing:
  `api.config.MAP_PROVIDER: *map_provider`, `ui.runtimeConfig.VITE_MAP_PROVIDER:
  *map_provider` (replacing the literal `"google-maps"`) and
  `web.mapProvider: *map_provider`.

  With an operator-managed signals Secret (`api.secrets.create: false`) the chart
  does not inject the cloud key — add `MAP_PROVIDER_API_KEY` to that Secret yourself.
- **Other** — `_alert_email`, `_aggregator_admin_emails`,
  `global.orgHierarchyEnabled` (default `true`).

---

## §E — Image tags

Pin per-service images in `opentofu/aws/<env>/global-images.yaml` (plaintext,
per-env): `api`, `ui`, `notification-service`, `search`,
`search-embeddings`; aggregator `web`/`api`/`worker`; `keycloak` (brand theme
tag, §C). Prefer immutable SHAs for prod; dev may track a branch tag.

---

## §F — Provision infra, deploy, wire up

By the point you reach this section, §A–§E above should already be reflected in
`opentofu/aws/<env>/global-values.yaml`, `global-images.yaml`, and the network/
consent/brand files. From here it's the **generic** flow — run
[deployment_guide.md Part A5–A8](deployment_guide.md#a5-provision-the-infrastructure)
exactly as written: provision infra, connect `kubectl`, deploy in order, set
`actingOrgId` before `deploy_aggregator`. Nothing about a new network/brand
changes those commands.

---

## §G — Validate

Run [deployment_guide.md → A10](deployment_guide.md#a10-verify) for platform
health and TLS. On top of that, for a new network/brand specifically:

1. **Hostnames** resolve and serve over TLS: seeker + provider + UI +
   aggregator + grafana hosts match `global-values.yaml`.
2. **Functional end-to-end:** run the signals functional QA runbook
   (`signals-dpg/docs/operations/e2e-purple-dot-runbook.md`) — register two
   aggregators → seeker QR link → provider bulk upload → connect actions →
   verify dashboards. (That runbook is the *functional* check; deployment_guide.md
   A10 is the *platform-health* check.)

**Acceptance:** a deployer following §A–§G stands up a fresh instance
end-to-end, with the network, brand, terms/policies, domains, and per-instance
config all set.

---

## Per-instance config surface — quick reference

| Concern | Where | Key(s) |
|--------|-------|--------|
| Identity | `global-values.yaml` | `_building_block`, `_environment`, `_cloud_storage_region` |
| Network file | `helm/signals/charts/api/files/networks/<net>.json` | + `api.schemas.networks` |
| Served network | `global-values.yaml` / `api.config` | `_network`, `SERVED_DOMAINS`, `NETWORK_CONFIG_LOCAL_FILE` |
| Brand skin | `global-values.yaml`, UI | `_brand`, `VITE_NETWORK_NAME`, `VITE_BRAND_NAME` |
| Email sign-off (signals) | `global-values.yaml` / `api.config` | `INSTANCE_NAME` — chart default `dpg`, the template sets it explicitly; keep it equal to `EMAIL_SIGNOFF` in aggregator-dpg `config/<network>/keycloak.env` so both services sign emails the same way |
| Brand theme | `global-images.yaml` | keycloak theme tag |
| Consent (signals) | `helm/signals/charts/api/files/consent/<net>[.<brand>].json` | `api.schemas.consentNetwork` / `consentBrand` |
| Consent (aggregator) | `helm/aggregator/files/consent/consent.json` | — |
| Domains / TLS | `global-values.yaml` | `_signals_public_hosts`, `_aggregator_host`, `_grafana_host` |
| Auth channels | `global-values.yaml` | `_msg91_*`, `_smtp_*` |
| Limits / rate | `global-values.yaml` / `api.config` | `ALLOW_EXTRA_SCHEMA_DATA`, `_api_rate_limit_*` `MARKERS_MAX_LIMIT` (`BULK_MAX_ITEMS` = optional api env override) |
| Map listings (signals) | `global-values.yaml` / `ui.runtimeConfig` | `VITE_MAP_MARKER_CAP` (per domain), `VITE_MAP_CLUSTER_RADIUS_PX` |
| Peer auth (inter-instance) | `global-values.yaml` / `api.config` | `PEER_AUTH_MODE` — `enforced` (template default) requires a valid `INSTANCE_SHARED_SECRET`-signed token on every peer request. The template governs **new** environments only: each live environment keeps its own `global-values.yaml` in the private deployment repo (see deployment_guide.md, "Each live environment has its own values file in the private deployment repo"), and those must be updated separately or nothing changes there. Before enabling it anywhere, confirm every peer instance in the network carries the **same** `INSTANCE_SHARED_SECRET` — the value is generated per environment, so two instances provisioned by separate `install.sh` runs do **not** share one by default. |
| Image tags | `global-images.yaml` | per-service `repository`/`tag` |
| Secrets | generated → `global-secrets.yaml` | `AUTH_SECRET`, DB/Redis passwords |
| actingOrgId | `global-values.yaml` (post-deploy) | `global.signalstack.actingOrgId` |

See [deployment_guide.md](deployment_guide.md) for the full `install.sh` command
reference and the symptom→fix troubleshooting table.
