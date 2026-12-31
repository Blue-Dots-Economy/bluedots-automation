# CLAUDE.md — helm (application deployment)

Guidance for the Helm half of the repo. Read the root `CLAUDE.md` first (the critical directory/chart/release/namespace table, the strict deploy order, the values-file architecture). Per-chart `README.md` files (`helm/README.md`, `helm/monitoring/README.md`, etc.), `DEPLOYMENT.md` and `docs/services-reference.md` cover standalone-deploy and instance-file detail; this file covers the Claude-specific gotchas that span or aren't obvious from the charts.

## The charts

Ten parent charts live under `helm/`, each with its own `README.md` for values. Release names and namespaces are in the root `CLAUDE.md` table; `deploy_all_services` order is in `deploy/deploy_services.sh`.

- **`monitoring/`** (chart `monitoring`) — `kube-prometheus-stack` (Prometheus Operator + Prometheus + Alertmanager + node-exporter + kube-state-metrics, **and the monitoring CRDs** others depend on), `loki`, `alloy` (DaemonSet log shipper, replaced Promtail), `jaeger`, Grafana (`_grafana_host`). The stock kube-prometheus ruleset is **disabled** (`defaultRules.create: false`) — alerting is a curated `additionalPrometheusRulesMap`. See `helm/monitoring/README.md`.
- **`common-services/`** (chart `platform`) — Kong ingress, cert-manager + `letsencrypt-prod` issuer, shared Postgres (disabled by default when RDS is used), Redis, metrics-server. The `data-postgres`/`data-redis` Secrets in the `common-services` namespace are rendered from `global.secrets.postgres.*` / `global.secrets.redis.password` in `secrets.yaml`. The Bitnami `postgresql` subchart runs the org **portable-pgvector** image (`ghcr.io/blue-dots-economy/postgres-pgvector`, #93) — a Postgres + pgvector + PostGIS + pg_partman build, with pgvector compiled without AVX-512 so it doesn't SIGILL on non-AVX-512 nodes; it needs the `image.*` override plus `allowInsecureImages`, since the Bitnami chart otherwise refuses a non-Bitnami image.
- **`keycloak/`** (chart `keycloak-platform`) — the **shared** Keycloak. One instance, one realm, **both DPGs' clients**. Its own release in the `common-services` namespace (see the deadlock note below). Owns this repo's realm artefact (`charts/keycloak/files/realm.json`) plus the two realm-reconciliation scripts.
- **`notification-service/`** (chart `notification-service`, wraps the `dpg-notification-service` subchart) — its own release in the **`bd-notifications`** namespace; the Service is `notification-service`, which keycloak and the signals api call. Not a subchart of `signals`.
- **`signals/`** (chart `dpg`) — api and ui only. Connects to the shared DBs in `common-services`. The `match-score` subchart (the external dpg-scoring service) was removed in #89 — match-score now calls signals-search `POST /v1/relevance`.
- **`search/`** (chart `search`) — search api, worker and `search-embeddings`, its own release in the **`bd-discover`** namespace; the Service is `search`, which the signals api calls. Deploys after signals because the worker needs the `item_search` table the signals migrate Job creates.
- **`aggregator/`** (chart `aggregator-dpg`) — web (BFF), api, worker. Vendored `ingress-nginx`/`cert-manager` subcharts are **disabled** (`platform` owns them). Keycloak is no longer here. The worker liveness probe is an `httpGet` on `/healthz` (aggregator-dpg#675), not an `exec` — the DHI-based image has no shell.
- **`sunbird-rc/`** (chart `sunbird-rc`) — Sunbird RC identity service and Vault for profile verification, its own release in the `sunbird-rc` namespace; off by default (`sunbird-rc-overrides.yaml`). See *Sunbird RC* below.
- **`campaign-manager/`** and **`s3-export/`** — off by default (`global.enabled` in `campaign-manager-overrides.yaml`). `s3-export` is not part of `deploy_all_services`; it is deployed with `deploy_s3_exporter`. See their READMEs.

Resource requests/limits (Kong `replicaCount: 2`, cert-manager, Redis, `postgresBootstrap`, metrics-server, app replicas/HPA/PDB) live in the instance's `global-resources.yaml` (copied from `deploy/template/`), not per-chart values. Per-release settings sit in `<release>-overrides.yaml` in the instance folder.

## Shared Keycloak — the things that will bite you

**It is a separate release on purpose.** The `keycloak` database is created by
common-services' `postgres-bootstrap-job`, a **post-install hook** (weight 0), and
`deploy_common_services` runs `helm upgrade --install … --wait`. Helm installs main
resources, waits for Ready, and only *then* runs post-install hooks. A Keycloak
Deployment inside that release would crash-loop on the missing database while the
hook that would create it never runs → the release deadlocks and times out at 5m.
Also note Helm renders **every** chart in a `charts/` directory, not just those
listed as `dependencies` — so simply dropping the chart under
`common-services/charts/` reintroduces the deadlock even without a dependency
entry. Hence `helm/keycloak/` as a top-level chart, deployed by `deploy_keycloak`
between common-services and signals.

**The realm is this repo's artefact, not a mirror.** `infra/keycloak/` in
aggregator-dpg and signals-dpg are independent **developer-local** setups. They are
not upstream of this repo and are *supposed* to differ from what deploys. Build
with `scripts/build-realm.sh <app-repo realm.json>` (applies the hardening
transform) and gate with `scripts/assert-realm.sh` — which CI runs. Do **not** add
a "drift from upstream" diff; it would fail on the intentional differences.
The deployment realm also carries edits made **here only** (event logging #217,
campaign-manager's OTP browser binding), so a straight `build-realm.sh` run over the
current app-repo realm reverts them — `assert-realm.sh` catches the binding, not the
event settings. Diff the result and port back anything it drops.

**Four hardening steps that are invisible when they regress:**
- The local realms carry `localhost` entries in `redirectUris`, `webOrigins` and —
  easy to miss — the `##`-delimited `post.logout.redirect.uris` *attribute*. Those
  widen a production OAuth client's allow-lists. `assert-realm.sh` fails on any of
  them.
- `sslRequired` is `external`, not `all`: Keycloak exempts **private** source
  addresses, so the in-cluster init Job keeps working over plain HTTP while
  external callers must use HTTPS. A `kubectl port-forward` session comes from a
  non-private address and gets `403 HTTPS required` — expected, not a fault.
- `user_id`, `decision_made`, `aggregator_type`, `org_id` and `signalstack_org_id` are
  declared **admin-only** in the user profile. Only
  service accounts write them, through the admin API, and they feed token claims
  the apps act on. `build-realm.sh` forces the declarations (H4),
  `assert-realm.sh` checks them (A10), and `apply-user-profile.sh` re-applies
  them to existing realms and fails the init Job unless all of them are
  admin-only. `unmanagedAttributePolicy` stays `ENABLED` for every other
  attribute.
- `org_id` is the coordinator's `organisations.id`, written by the aggregator API.
  `aggregator-portal` and `signals-ui` map it to the `signals_acting_orgs` claim
  Signals checks (`assert-realm.sh` A15); `apply-user-profile.sh` updates the mapper
  on an existing realm.
- `user_id` is the coordinator's `users.id` and the only id the apps read; it
  replaces `aggregator_id`. `aggregator-portal` and `campaign-manager` map it,
  no client maps `aggregator_id` (`assert-realm.sh` A12, A13), and the realm
  does not declare `aggregator_id` (A10). On an existing realm,
  `apply-user-profile.sh` adds the `user_id` mappers and removes both clients'
  `aggregator_id` mappers. It keeps `aggregator_id` declared admin-only while
  any user still stores a value, and drops the declaration on the first run
  after none does. New coordinators get `user_id` at creation. Existing ones get
  it from the aggregator's instance-upgrade Job
  (`aggregator-api.instanceUpgrade.enabled=true`), run with the app up and
  before users sign in again, in this order, each with `--dry-run` first and
  again after until it reports nothing left to do:
  `instanceUpgrade.args={backfill-user-id}` copies `aggregator_id` into
  `user_id`, then, after a sign-in smoke test and a Keycloak database snapshot,
  `instanceUpgrade.args={remove-aggregator-id}` removes `aggregator_id`; then
  re-run `deploy_keycloak` so the init Job drops the declaration. Neither is
  part of `run-all`. A coordinator without `user_id` cannot sign in, and once
  `remove-aggregator-id` has run, rolling the app back needs the snapshot.
  Full procedure: `docs/user-id-claim-rollout-runbook.md`.
- `aggregator_type` is **multivalued**: a coordinator can serve several profile
  types, and the aggregator reads them from the token as a JSON array. Both the
  user-profile attribute and the `aggregator-portal` mapper must be multivalued.
  `build-realm.sh` forces both (H4, H5), `assert-realm.sh` checks both (A11), and
  `apply-user-profile.sh` switches an existing realm's mapper in place and fails
  the init Job if the switch fails. Single-valued, every coordinator silently
  keeps only one of their types. The `campaign-manager` mapper stays
  single-valued; nothing reads that claim.

**signals-ui lives on different hostnames to Keycloak.** `__PUBLIC_BASE_URL__` is
the Keycloak/aggregator host; the signals UI is served from `global.publicHosts` (a
**list**). Substituting the Keycloak host into signals-ui's allow-lists fails login
with `invalid_redirect_uri` in any real deployment — and works fine locally, where
both are localhost. `render-realm.sh` therefore rewrites signals-ui's
redirect/origin/post-logout fields from `SIGNALS_ORIGINS` (built by Helm from
`global.publicHosts`). If that is empty the script warns and leaves the
single-host fallback.

**The realm name has no literal default anywhere.** `global.keycloakRealm` is
required and consumed by three charts (keycloak, aggregator, signals) — they must
agree or tokens validate against the wrong issuer. It is also the realm segment of
the Kong login-rate-limit route, which is now *derived*: it used to be a hardcoded
`loginRateLimit.realm: aggregator`, so after any rename that route matched nothing
and the per-IP login limit **failed open silently**.

**Secrets are shared across namespaces by design.** The keycloak release RENDERS
the realm that defines the clients; the aggregator and signals AUTHENTICATE against
them. So the client secrets must be one value each — generated once into `secrets.yaml`
(`global.secrets.keycloak.*`, by `generate_secrets.sh`) and read by both. Watch two
traps: the keycloak chart's `secrets.keycloakPostgresPassword` comes from
`global.secrets.postgres.keycloakPassword` (**not** the aggregator database password
`postgres.aggregatorPassword`), and `secrets.signalsApiSecret`
(`global.secrets.keycloak.signalsApiClientSecret`) must equal signals'
`KEYCLOAK_API_CLIENT_SECRET`, which the signals chart reads from that same key.

**The init Job reconciles realm CONTENTS in place — step order is load-bearing.**
It runs four steps: render the realm (reusing the pod's own `render-realm.sh`, so
the substitution cannot differ), then `apply-realm-config.py`, then
`apply-user-profile.sh`, then `apply-portal-gate.py`.

`apply-realm-config.py` must stay **first**. The two scripts after it reconcile but
never CREATE a client — `ensure_acting_org_mapper` and `ensure_login_theme` both log
`client '<id>' not found — skipping` and **return 0**. Run them first and a realm
predating a realm.json change keeps its missing clients while the Job still exits 0:
a silent no-op. Reconciling clients first is what makes the rest effective.

**Sign-out settings are reconciled, not imported (#322).** Step 7 of
`apply-user-profile.sh` sets `backchannel.logout.url` (+ "session required") on
`aggregator-portal` and `signals-ui`, and adds every Signals origin to
signals-ui's post-logout list. The URLs are `init.backchannelLogout.*` in
`helm/keycloak/values.yaml`: **in-cluster service addresses**, because Keycloak
calls them directly, so they follow the aggregator/signals release and namespace
names. Without them, signing out of one app leaves the other app's session alive
until its token expires. Post-logout entries are only added, never removed.

**Realm EVENT logging ships in realm.json only — an existing realm does not get
it (#217).** `realm.json` now sets `eventsEnabled` + `adminEventsEnabled`
(30-day event expiry, 90-day admin-event expiry via the `adminEventsExpiration`
attribute, 14 login/registration event types). Nothing in the init Job
reconciles those fields, and realm import applies only to an **empty** realm — so
a freshly bootstrapped cluster records who changed what and who could log in,
while every realm that already exists keeps whatever it was set to by hand. The
gap it closes cost about a day during the 2026-09-11 login incident (`event_entity`
empty on KA-Dharwad). Turn it on manually on existing realms, or add it to
`apply-realm-config.py` if this needs to stop being a bootstrap-only property.

It uses Keycloak's own `partialImport` with `ifResourceExists: SKIP`, never
OVERWRITE — re-creating an existing client changes its service-account user id, and
those ids are referenced from the aggregator database. The one in-place change it
makes to an existing client is switching `serviceAccountsEnabled` ON when realm.json
has it (client id and secret unchanged); it never switches it off. The import carries
`roles.client` too, so a new client arrives with its roles (notification-service's
`notify:send` / `templates:admin`). It then grants every client role listed in a
service account's `clientRoles` — `realm-management` or any other client — that
the live SA user lacks: creating a client with `serviceAccountsEnabled` makes the
SA user but grants it nothing, and import never updates an existing SA's
mappings. Grants are add-only; a referenced client or role that does not exist
after import fails the Job. Verified on 26.7.3 + OTP SPI against the pre-NS realm:
run 1 added the client + 2 roles and granted signals-api `notify:send`, run 2
`added=0 skipped=14`, signals-api client id/secret/SA user id unchanged, and its
`client_credentials` token carried `aud` `notification-service` with role
`notify:send`.

It strips `authenticationFlowBindingOverrides` before importing: a binding
references a flow by id, and importing a client whose flow does not exist yet fails
with an opaque HTTP 500. `apply-portal-gate.py` owns that binding and reconciles it
every run anyway.

**Scope: drift, not migration.** On a fresh realm import this step is a no-op —
everything already exists. Its job is a realm that has *drifted* from `realm.json`
after the fact, which is precisely what used to fail silently. Migrating an existing
environment onto the unified realm is a separate procedure
(`docs/unified-keycloak-migration-runbook.md` §6): the new realm is imported fresh
and users are copied in with ids preserved. Verified on 26.5.5: 5 clients + 3 roles
added to a deliberately stale realm, idempotent on re-run
(`added=0 skipped=10`), existing client id, service-account user id and client
secret all unchanged.

## notification-service SMS vendor + alerting

**`SMS_PROVIDER` is read at module load, so a typo crashloops the whole service.**
`src/lib/providers/sms/index.ts` selects the vendor at import time and throws on an
unknown value — deliberately, because falling back would send through the wrong
vendor with the wrong sender id and DLT entity. The blast radius is *not* just SMS:
the throw happens before the app serves anything, so email and WhatsApp go down
too — the provider registry `require`s every folder under `providers/` in one
loop at import time, so one vendor's throw takes all channels with it.
Values are `msg91` (default), `pinnacle` or `muzztech`, set as `notification-service.config.SMS_PROVIDER` in `notification-service-overrides.yaml`.

**One vendor's settings live in one file.** Pinnacle's credentials *and* its
non-secret DLT settings (sender id, entity id, template id, message body) are all
entered in `secrets.yaml` under `global.secrets.pinnacle`, and Muzztech's under
`global.secrets.muzztech` — the notification chart maps them into its `config:`/Secret.
Splitting them across `global-values.yaml` and `secrets.yaml` is how half of a
vendor's configuration goes stale.

**Pinnacle event templates are a list, not env vars.** `notification-service.pinnacleTemplates` (rows in the OTP row shape) renders `<fullname>-pinnacle-templates`, mounted at `/app/pinnacle/pinnacle-templates.json`, and the deployment sets `PINNACLE_TEMPLATES_FILE` to it. Empty (the default) renders nothing. The rows live in the gitignored `pinnacle-templates.yaml` in the instance folder (seed it from `deploy/template/pinnacle-templates.example.yaml`), which `deploy_notification_service` and `dry_run` layer only when it exists: real DLT ids and approved wording are per-deployment, like `secrets.yaml`. NS seeds the rows into its template table at boot and inserts only rows it does not already have, so the file must be in place before the first deploy of an NS image with persistence; a later edit restarts NS (`checksum/pinnacle-templates`) but does not change a live template, which is edited through the NS admin API. The four `PINNACLE_TEMPLATE_*_OTP` env vars are separate.

**Those inputs default to `""`, not `UPDATE_THIS_VALUE`.** The charts filter empty
values out of the ConfigMap/Secret (the one exception is `SMS_LOGIN_OTP_TEMPLATE_ID`, whose placeholder is also dropped), so empty `secrets.yaml` entries leave them
genuinely *unset* and every "not configured" guard downstream fires. A non-empty
placeholder passes all of them instead: the app sees each key present, does not
dead-letter, finds no template tokens to fail on, and sends a message whose text is
literally `UPDATE_THIS_VALUE` with no OTP in it.

**Keycloak → notification-service HMAC is one input rendering two halves.**
`global.secrets.notification.keycloakSecret` produces both the keycloak release's `secrets.smsHttpSecret`
and the `keycloak` key id inside notification-service's `internalSecrets.json`. Two separate inputs
would drift into a permanent `401` that looks like a code bug. The same applies to
`SMS_LOGIN_OTP_TEMPLATE_ID`: notification-service reads *that* name (Keycloak's SPI
reads its own `MSG91_TEMPLATE_ID`, rendered by the keycloak chart), and without it NS
falls back to a hardcoded literal flow id that is not what any cluster is configured
with. `global.secrets.msg91.templateId` feeds both.

**Keycloak has two OTP transports that can reach notification-service.**
`keycloak.smsProvider: http` (SMS OTP) and `keycloak.otpEmailProvider: http` (email
OTP; default `smtp`, which renders no env and keeps the realm's SMTP server). Either
one on `http` renders the shared NS connection (`SMS_HTTP_*`, default URL
`…/v1/notify`, HMAC v2, secret `SMS_HTTP_SECRET`); `http` email also renders
`KC_SPI_OTP_EMAIL__PROVIDER`. Both need the OTP plugin jar built after Plan F3 in the
image (`dockerfiles/keycloak/providers/README.md`). `helm/keycloak/tests/render_test.sh`
(run in CI) asserts the combinations.

**NS sends every email as `EMAIL_FROM_NAME <EMAIL_FROM_ADDRESS>`.** `global-values.yaml` sets the
address from `_smtp_user` and the name from `_smtp_from_display`, the same identity
Keycloak's emails show. The chart refuses to render without `EMAIL_FROM_ADDRESS`, since
every v1 email would otherwise fail permanently. A cluster that wants a different NS
From name (up-sdm uses "UP SDM") sets `notification-service.config.EMAIL_FROM_NAME` in
its `global-values.yaml`. On an SMTP relay (`SMTP_HOST`), `SMTP_FROM` (also `_smtp_user`)
decides the mailbox in the From header when set, as does `SMTP_USER` on `smtp.gmail.com`,
so the two stay on the same mailbox. With `SMTP_AWS_SES=true` the From is
`EMAIL_FROM_ADDRESS` itself, so it is set to a verified SES identity.

**notification-service needs its own Postgres database.** The `notification` database,
role and `pg_partman` (schema `partman`) are created by the common-services
`postgresBootstrap` job; NS reads `DATABASE_HOST/PORT/NAME/USER/SSL` from its ConfigMap
(`global.cloud.postgres.host` in `cloud-values.yaml`, written by `provision_infra.sh`, else the chart's `postgres.host`) and
`DATABASE_PASSWORD` from its Secret — `global.secrets.postgres.notificationPassword`. NS migrates its own schema on boot, so deploy
common-services before an NS image that carries persistence. ALIMCO-TCS must move its
Ansible-Vault `global-values.yaml` to SOPS before this rolls out there. `NS_NETWORK` comes from `global.cloud.signals.network` in `cloud-values.yaml`. To grant template/policy admin to an HMAC caller, give its `internal-secrets.json` entry `"scopes": ["notify:send", "templates:admin"]` (an entry without `scopes` can only send).

**Every cluster has an NS operator key: key id `ns-admin`.** Its secret is `global.secrets.notification.adminSecret` in `secrets.yaml`, generated per instance by `generate_secrets.sh` (`openssl rand -hex 32`, 64 hex chars; a value already set is never replaced). The notification-service chart renders it into `internal-secrets.json` with `"scopes": ["templates:admin"]`, so it covers the whole admin API (`/v1/admin/*`, including draft publish and verification reads) and DLQ replay (`POST /failed/retry`), and holds the admin scope only (`/v1/notify` stays with the service keys). To use it, read the value from the NS internal Secret (`notification-service-internal` in the `bd-notifications` namespace, key `internal-secrets.json`, entry `ns-admin`):

```bash
kubectl -n bd-notifications get secret notification-service-internal \
  -o jsonpath='{.data.internal-secrets\.json}' | base64 -d | jq -r '."ns-admin".secret'
```

(the same value sits in the instance's `secrets.yaml`). On an existing instance whose `secrets.yaml` predates the key, add `adminSecret: ""` under `global.secrets.notification` (copy it from `deploy/template/secrets.yaml`; `generate_secrets.sh` stops and lists missing keys), run `bash generate_secrets.sh`, then `deploy_notification_service`. With the key absent the `ns-admin` entry is not rendered; with an empty value it renders a blank secret, which NS skips at boot. Send `X-NS-Key: ns-admin` and sign each request with HMAC v2 as the notification-service README describes ("HMAC v2 signing"; its Admin API section has a ready `ns_curl` helper), from inside the cluster, for example via `kubectl -n bd-notifications port-forward svc/notification-service 3000`. An entry whose `secret` is `""` (e.g. `keycloak` when `global.secrets.notification.keycloakSecret` is empty) is skipped with a boot warning, not a boot failure. Bearer callers need a `notification-service` client role in the realm (granted on their service account in `realm.json`) and their client id in `NS_AUTH_ALLOWED_AZP`.

**NS needs `global.secrets.notification.recipientHashKey`.** It becomes `NS_RECIPIENT_HASH_KEY` in the NS Secret; NS keeps only a keyed hash and the last 4 digits of each recipient on its delivery records and refuses to start without the key. On an existing instance add `recipientHashKey: ""` under `global.secrets.notification` (copy it from `deploy/template/secrets.yaml`), run `bash generate_secrets.sh`, then `deploy_notification_service`. Never rotate it casually: records hashed with the old key stop matching lookups.

**notification-service content (T&C urls/text) is an optional ConfigMap.** Set `notification-service.content` (`{version, entries: {<dotted.key>: {<locale>: <value>}}}`, keys like `tnc.in_force.url`, locales like `en`/`hi-IN`) and the chart renders `<fullname>-content` (key `content.json`), mounts it as a directory (no `subPath`, so edits propagate) at `/app/content`, and sets `NS_CONTENT_FILE`. It is deliberately not under `/app/config`, which is the read-only internal-secrets mount. Edits reach the pod via kubelet sync and NS reloads the file every 30 s, so no restart is needed (the `checksum/content` annotation still rolls pods on a Helm upgrade). Setting `content` also renders the `notification-service-content` alert group (`NotificationContentLoadFailing`, `NotificationContentStale`): NS keeps serving the last good snapshot when a reload fails, so a broken ConfigMap edit is otherwise silent. `ns_content_loaded` is restamped on every reload and its series are never deleted, so staleness is `max` across versions (threshold `metrics.prometheusRule.contentStaleSeconds`, default 600). The keys present are the only ones templates can reference via `content_ref`; empty `content` renders nothing. `content.version` is required (the render `fail`s without it), and a numeric version is written as a string, since NS rejects a non-string version.

**NS catalogue rides fetch-configs.** Each cluster's notification-service catalogue (templates + policies) comes from bluedots-schemas, the same repo and ref as the signals network/consent files, as two files from the same directory: Signals' `ns-catalogue.json` and aggregator's `ns-catalogue.aggregator.json` (written by aggregator's own generator). `scripts/fetch-configs.sh signals` fetches the first and `fetch-configs.sh aggregator` the second (both run by `deploy_services.sh fetch_app_configs` into the instance's `app-configs/`; `use_app_configs` copies them into the chart), into `helm/notification-service/charts/notification-service/files/catalogue/` (gitignored), sharing one `fetch_catalogue` step: `<network>/<brand>/<file>` when the `_brand` anchor is set, and `<network>/<file>` only when `_brand` is empty. A branded cluster always uses its brand catalogue, because seeding keeps whichever copy reaches the first boot (brand and network copies differ substantially, e.g. ALIMCO). Both files are **required**: the deploy stops when either is missing on the ref, when the fetch fails, or when it is not a catalogue (`version` plus `templates`/`policies` arrays). The shape check needs `jq`, so `jq` is required on the deploy host and the script stops with a clear message when it is absent. The script logs the path it used. The chart files are cleared before each copy, because the chart renders on **file presence**: with either file, it renders `<fullname>-catalogue` (one key per file present, byte-for-byte, so NS's own `{{token}}` placeholders pass through), mounts it as a directory at `/app/seed` (distinct from `/app/config` and `/app/content`) and sets `NS_SEED_FILE` to the files present, comma-separated, Signals' first (`/app/seed/ns-catalogue.json,/app/seed/ns-catalogue.aggregator.json`). Without either (CI's bare `helm template`, a hand render) none of the three render, so NS never sees a `NS_SEED_FILE` that points nowhere. **Seeding is absent-only:** NS reads the files once at boot and inserts only the templates and policies it does not already have. A catalogue change therefore adds new rows and never rewrites live copy; edit existing templates through the NS admin API. A `checksum/catalogue` annotation restarts NS on a catalogue change so the new rows are seeded. **A bad catalogue fails NS's boot** (a missing, invalid or oversized file, or a template or policy key in both files), so the chart pins `strategy: RollingUpdate` with `maxUnavailable: 0` and `maxSurge: 1` (old pods keep sending until a new pod is ready; do not switch NS to `Recreate`), and `deploy_notification_service` runs `helm upgrade --atomic`, so a failed rollout rolls the release back and restores the previous catalogue ConfigMap instead of leaving it for the next pod restart to trip on. **Release order:** NS must run an image with multi-file seeding before a cluster takes this chart: an older NS reads the comma-separated list as one path that does not exist and seeds nothing. Instances with `app_configs.source: local` keep their saved `app-configs/` (without the aggregator file) until `fetch_app_configs` is re-run, so re-run it as part of the rollout. `helm/notification-service/tests/render_test.sh` (run in CI) asserts the no-file, Signals-only and both-files renders, and the pinned rollout strategy.

**NS bearer auth is derived, and optional.** `NS_KEYCLOAK_ISSUER` / `NS_KEYCLOAK_JWKS_URI` are not values: the `dpg-notification-service.keycloakEnv` helper builds them from the same realm/public-base/internal-base chain as the signals api ConfigMap (including the `global.keycloak.host` → `global.publicHost` fallbacks every environment relies on), so the issuer NS checks is the one signals validates. Unlike signals, an unresolved realm or public base is not a render failure: neither variable renders, bearer auth stays off and NS keeps serving HMAC callers. A token is accepted only with `aud: notification-service`, which Keycloak adds because the caller holds a `notification-service` role — no audience mapper on the calling client.

**Alert rules are unit-tested, because PromQL bugs render as valid YAML.**
`helm/notification-service/tests/run.sh` (promtool, mirroring `helm/monitoring/tests/`) is wired
into CI. Two defects it exists to catch, both of which passed `helm lint` and
`helm template` cleanly:

- **`increase()` on a gauge.** `ns_queue_depth` is a gauge; `increase()` applies
  counter-reset correction, so draining the DLQ via `/failed/retry` reads as a reset
  and extrapolates upward — the act of clearing the DLQ fires the DLQ alert. Use
  `delta()`.
- **A failure ratio with no volume floor.** The denominator counts *attempts*, so one
  message walking the 5-attempt ladder is already a ratio of 0.8. The floor has to
  sit above that (~0.008/s for a single retried message) or it is decorative —
  0.02/s is the tested value.

Keep `namespace` in every `sum by (...)`: Alertmanager's `group_by` and its
`equal: [namespace, alertname]` inhibit rules both reference it.

**Log-based alerts go through the Loki ruler, not promtool.** The aggregator has no
`/metrics`, so its config alerts (`monitoring/templates/loki-rules-aggregator.yaml`,
switch `lokiAlerts.aggregator.enabled`) are LogQL rules in a ConfigMap labelled
`loki_rule`. Loki's sidecar writes them to `/rules/fake` (the ruler reads
`<dir>/<tenant>`, and the tenant is `fake` with auth off) and the ruler sends to the
same Alertmanager. They match log text: the voice bot alert keys on the aggregator's
`"finding":"voice_bots_dropped"` and the load alert on `network-config.load` with
`"status":"failure"`. Renaming either silently stops them; promtool does not cover them.

## Sunbird RC (identity service + Vault)

`helm/sunbird-rc/` vendors two subcharts from the Sunbird RC team (`charts/vault`, `charts/identity-service`), changed only by removing comment lines, rendering the identity chart's database Secret only when `global.db.password` is set, building `WEB_DID_BASE_URL` from `global.sunbirdRc.didHost`, and removing the identity Ingress (the service runs with auth off, so it must never be public); our additions live in the umbrella `templates/`. Three things that are easy to get wrong:

- **`deploy_sunbird_rc` must not use `--wait`.** Vault's setup Job is a post-install hook that writes the `vault-token` Secret; the identity service is not Ready until then. With `--wait` Helm waits for Ready before running hooks, so the release deadlocks (the same shape as the Keycloak note above). The function installs, then runs `rollout status`.
- **Never delete the `sunbird-rc` namespace.** The setup Job creates `vault-keys` (unseal keys + root token) with kubectl, not Helm, so it survives `helm uninstall` but not a namespace delete, and without it Vault's data can never be unsealed. `destroy_sunbird_rc` is uninstall-only, like `destroy_keycloak`.
- **The DID host is one setting, `global.sunbirdRc.didHost` (`<host>[:port]`, no scheme or path).** `global-values.yaml` sets it from the same anchor the aggregator and Signals trust checks read, so they cannot disagree; if they did, Signals would reject every record. A path would make every DID `did:web:<host>:<path>:<org>`, which they reject, so the umbrella template fails the render on any other form.

The release creates its own `identity` role and database, the campaign-manager way: a pre-install/pre-upgrade hook Secret holds a password generated on first install (read back with `lookup` on later runs), and a hook Job logs in with `global.secrets.postgres.adminPassword` from `secrets.yaml` and creates the role and database, or re-syncs the role's password. No new secret is generated; the host is `global.db.host`, falling back to `global.database.host` from `cloud-values.yaml`.

## Cluster Autoscaler (#1.6)

`common-services/templates/cluster-autoscaler.yaml` (first-party, not a vendored subchart) ships the Kubernetes Cluster Autoscaler as SA + cluster-wide RBAC + Deployment, gated by `clusterAutoscaler.enabled` (**default OFF**). It scales the EKS managed node group's ASG between `cluster.nodes_min` and `cluster.nodes_max` in the instance's `infra.yaml` (template **2 / 6**; `infra/aws/_common/eks.hcl` reads them directly) via ASG auto-discovery (`--node-group-auto-discovery=asg:tag=k8s.io/cluster-autoscaler/enabled,...`; the node group carries those discovery tags, and EKS propagates them to the ASG). AWS access is **IRSA**, not node creds: `infra/aws/modules/eks/main.tf` adds a `cluster_autoscaler_irsa` role (scoped `attach_cluster_autoscaler_policy`, bound to `common-services:cluster-autoscaler`) and exports **`cluster_autoscaler_role_arn`**.

**To enable per instance:** `bash provision_infra.sh aws eks apply` (creates the IRSA role + retags the node group), then in `common-services-overrides.yaml` set `clusterAutoscaler.enabled: true`, `clusterAutoscaler.clusterName: <name>-<environment>-cluster`, `clusterAutoscaler.awsRegion` and `clusterAutoscaler.serviceAccount.roleArn: <cluster_autoscaler_role_arn output>`, then `deploy_common_services`. Runs in the `common-services` namespace with cluster-wide RBAC. Default-off because bluedots CI runs no Helm/k8s validation — validate with a live `deploy_services.sh dry_run` first.

## Ingress is Kong, not nginx

`common-services` vendors both `ingress-nginx` and `kong` subcharts, but the committed default is **Kong** (`kong.enabled: true`, `ingress-nginx.enabled: false`). Kong (DB-less) is the sole controller and the cluster-default IngressClass; every app Ingress sets `ingressClassName: kong`. Rate limiting is `KongClusterPlugin` tiers (`rl-agg-web`, `rl-agg-api`, `rl-agg-auth`, `rl-signals-api`, `rl-signals-ui`, `rl-monitoring`) in `helm/common-services/values.yaml`, attached per route via the `konghq.com/plugins` annotation, counters in the shared Redis (`policy: redis`). DNS points public hosts at the Kong proxy LB: `kubectl -n common-services get svc common-services-kong-proxy`.

**Correlation id (#2.4).** `kong.correlationId.enabled` (default **on**) renders `templates/kong-correlation-id.yaml` — a GLOBAL `KongClusterPlugin` (`global: "true"`, like `prometheus`) that stamps `X-Request-Id` on every inbound request lacking one (an inbound value is preserved) and echoes it downstream. Downstream services honour + log it as `x-request-id` and the aggregator forwards it to Signals, so a request traces across Kong → aggregator → Signals → search. `correlation-id` is a bundled Kong plugin, so no CRD change is needed (the `KongClusterPlugin` kind is already applied by `apply_kong_crds`).

**Per-IP OTP-abuse rate limiting (#69).** `otpRateLimit.enabled` (default **on**, via `_otp_rate_limit_enabled`) renders `otp-ratelimit-ingress.yaml` in both the signals `api` and the shared `keycloak` charts — a more-specific Kong Ingress on the OTP endpoints with a per-IP `rate-limiting` KongPlugin (counters in shared Redis). Limits: `_signals_otp_per_minute` (default 5) and `_aggregator_otp_per_minute` (default 20). Independent of the global per-API rate limit (`_api_rate_limit_*`, default off). Bundled Kong plugin — no CRD change. Tightening these too far can lock out legitimate logins.

**The signals half goes inert with signals-dpg#757 — but only once that release is deployed.** It guards `POST /api/auth/unified-otp/request`, better-auth's OTP-send endpoint. #757 removes the whole `/api/auth/*` mount, but deployed environments pin images that predate it, so this limiter is **still live** today, and on an environment still on `AUTH_PROVIDER=betterauth` (OneTAC) it guards the actual login OTP path. The same applies to the `/api/auth` entry in `apiRateLimit.groups`: keep both until a #757 release is on every environment, then remove them with OneTAC's cutover (bluedots-infra-deployments#32). Dropping the group early silently moves `/api/auth/*` to the 10000/min catch-all. After #757, login OTP is sent by the Keycloak OTP SPI and limited by the **keycloak** limiter (`_aggregator_otp_per_minute`). Signals still sends **guardian** OTPs itself: from `POST /api/v1/auth/minor-signup` (in the 120/min `/api/v1/auth` group), and from the item and action writes that need a guardian's approval. The app's per-contact caps apply to all of them. At that point, decide whether to repoint this limiter at the sign-up path or delete it.

**SSL-redirect + HSTS (#128, Issue #10).** Every browser- and API-facing Ingress in `helm/signals` (`ui`, `api`), `helm/search`, `helm/aggregator` (`web`, `api`) and `helm/keycloak` carries `ingress.forceSSLRedirect` + `ingress.hsts.*`, both default **on**, no-op unless `ingressClassName` is `kong`. Redirect adds `konghq.com/protocols: "https"` + `konghq.com/https-redirect-status-code`; HSTS is a per-chart `response-transformer` `KongPlugin` (`{fullname}-hsts`) injecting `Strict-Transport-Security`. The HSTS plugin is **combined** into the ingress's `konghq.com/plugins` list alongside the existing rate-limit-tier reference (comma-joined, not replacing it).

**Every route in a chart needs it, not just the catch-all.** Kong serves the most specific matching route and applies only *that* route's plugin set, so the generated more-specific Ingresses must re-attach the HSTS plugin and the protocol annotations themselves: `api-endpoint-groups-ingress.yaml` (per-API rate-limit groups, in signals-api/search/aggregator-api), signals-api's `otp-ratelimit-ingress.yaml`, and keycloak's `otp-ratelimit-ingress.yaml` + `admin-console-block-ingress.yaml`. Miss one and the highest-traffic and most sensitive API paths are precisely the ones answering over plain http with no header. **Add a new more-specific Ingress to any of these charts and it needs the same two blocks.** (Keycloak's admin-console block answers via `request-termination` in the access phase, so the response header may not reach the 403 itself; the force-SSL annotations are route-level and apply regardless, which is the part that matters there.)

`httpsRedirectStatusCode` is **308 on the api-ish charts (signals api + search, aggregator api, keycloak), 301 on the web/ui charts**. API routes carry POSTs (e.g. the aggregator-registration decision endpoint) and clients have historically re-issued a 301'd POST as a GET, silently turning a write into a no-op; 308 requires method and body to be preserved. Kong accepts only 426/301/302/307/308 and rejects the route outright otherwise, so each chart's main ingress template `fail`s the render on any other value rather than letting the route disappear at admission.

`hsts.preload` defaults to **false** and is opt-in per environment. It is the one directive that cannot be walked back on browser timescales: with `includeSubDomains`, a preload-list submission commits every subdomain to https-only and removal ships with browser releases months later. The header alone does not enrol a domain (that needs a submission at hstspreload.org), but do not turn it on without auditing every subdomain of the public host first.

ACME http-01 is unaffected — cert-manager's own solver Ingress serves the challenge path over http, separate from these routes' https-only restriction (verify on first renewal). Keycloak normally shares the aggregator's host, whose `web` Ingress already sets HSTS for that name — HSTS is host-scoped, so its own block matters for the dedicated-host case (`global.keycloak.host`) and for a client whose first request is to `/auth`.

**Per-API rate-limit groups: `limit` is a cap, not an absolute.** `apiRateLimit.groups` entries render as extra Kong routes with their own per-IP counters, and an entry's `limit` is clamped to `min(limit, defaultMinute)` in `api-endpoint-groups-ingress.yaml`. An override exists to make one path *tighter* than the baseline, and a hardcoded number cannot do that portably: the dev cluster runs `_api_rate_limit_per_minute: 60` while the committed template default is 600, so an unclamped `limit: 120` on the pre-login paths would make them the **loosest** routes on the service there — the exact inverse of why the override was written. To genuinely loosen one path, raise the default and cap the others.

**The groups list is not self-maintaining and fails open.** It must match the api's mounted prefixes (`apps/api/src/routes/v1/v1_routes.ts`, plus the app-level `/api/auth` in `app.ts`). A prefix that is missing does not error — it falls through to the per-service catch-all tier (`rl-signals-api`, 10000/min), i.e. effectively unlimited. Note `/api/auth` (better-auth's own mount) and `/api/v1/auth` are **different prefixes**; Kong matches on path prefix, so listing one does not cover the other. signals-dpg#757 removes `/api/auth`, but its entry stays until a release containing #757 is deployed everywhere (see the OTP note above).

**Kong CRD gotcha:** Helm installs CRDs only from the top-level chart's `crds/` dir, only on first install — never from a subchart, never on upgrade. So `deploy_common_services` runs `apply_kong_crds` (`kubectl apply --server-side -f helm/common-services/crds/`) **before every helm upgrade**, or the controller crash-watches missing `KongClusterPlugin`/`KongPlugin` kinds. Don't remove that step thinking Helm handles it.

**Keycloak admin-console block (#1.7).** `keycloak.adminConsoleBlock.enabled` (chart default **off**; override via `global.adminConsoleBlock.enabled`) renders `helm/keycloak/charts/keycloak/templates/admin-console-block-ingress.yaml` — a more-specific Kong Ingress at `/auth/admin/master/console` with a `request-termination` (403) `KongPlugin`, mirroring the OTP-ratelimit ingress. It blocks the admin **console UI** from the public host while leaving `/auth/admin/realms/` (the admin **REST API**) reachable — aggregator-api's Keycloak admin client hits Keycloak through the public `KEYCLOAK_URL`, so blocking all of `/auth/admin` would break approval-time user provisioning. Reach the console via `kubectl port-forward` / VPN. Default off because it can only be validated by a live `deploy_services.sh dry_run`, not CI. A cleaner future step is to point aggregator-api's admin client at the in-cluster Keycloak service so all of `/auth/admin` can be blocked externally.

## cert-manager ACME workaround

`deploy_all_services` ends with `fix_acme_issuer_uri`, working around cert-manager v1.20.2 bug #7846: the controller never persists `status.acme.uri`, causing a re-registration loop that fails challenges with "No Key ID in JWS header". The function recovers the account id from a live challenge URL, patches the issuer status, and clears poisoned cert chains so they reissue. Teardown runs `cleanup_cert_manager_leftovers` because cert-manager CRDs + the ClusterIssuer carry a "keep" policy and survive `helm uninstall`, bricking the next install. If TLS certs are stuck (`kubectl get challenge -A`), this is the first thing to check.

## actingOrgId — a manual step between signals and aggregator

`aggregator` values' `global.signalstack.actingOrgId` only exists **after** the signals migrate-job seeds the `organization` table. After deploying signals, run `bash scripts/get-signalstack-org-id.sh` (queries shared Postgres for the `network_service` org id), set it as `global.signalstack.actingOrgId` in the instance's `global-values.yaml`, then deploy aggregator. The script handles **both backends**: it reads the host from the signals API's own ConfigMap, then execs into the in-cluster Postgres StatefulSet, or — when that host is RDS, where the Bitnami subchart is disabled and no such pod exists — into **`rds-relay`'s `psql` sidecar** (`default` ns; the relay template pins that namespace even though it ships in the common-services chart). Same shape either way, just a different pod. With no relay deployed it falls back to a throwaway pod on an EKS node, the route the `postgresBootstrap` Job uses. It keys off the API's configured host rather than which Postgres happens to be deployed, so a half-migrated cluster can't silently return a stale id from the old database. The aggregator api and worker use it for campaigns sent by the network admin; without it those campaigns fail.

## Signals schema — applied from the api image (no vendored `schema.sql`)

The signals migrate-job does **not** vendor a `schema.sql` in this repo. A `migrate-ddl` initContainer runs the **api image itself** (`node apps/api/scripts/migrate.mjs`, i.e. `db:migrate:deploy`) as the app DB role: extension **preflight** → auto-baseline (legacy cutover) → one Drizzle `migrate()` over the committed `apps/api/drizzle/` ledger (declarative tables + the raw partitioned/geo tables as custom migrations). Because the schema ships inside the image and runs from that same image, the deployed schema always matches the running api build — **parity is automatic, nothing to keep in sync here**. A second `provision` container then upserts the **service apikeys** from the only SQL still vendored, `provision_service_users.sql`. Extensions are created upstream by `common-services` (`postgresBootstrap`) as the RDS master; the migrate step **asserts they exist and aborts loudly if not** (it never creates them — the app role is not a superuser).

### Service apikeys — adding one is a four-file change

`provision_service_users.sql` seeds one org + service account (`users` + keycloak `user_identities` + `member` with role `service`, never the old `user` table) + `apikey` row per integrating service, finding an existing account through the org's service `member` row, and hashes the raw key as `base64url(sha256(raw))`. That hash is a **cross-repo contract**, not a better-auth artefact: signals-dpg#757 removed better-auth but kept the `apikey` table and this exact format (byte-identical to the retired `@better-auth/api-key` `defaultKeyHasher`), because the api's in-process verifier (`plugins/auth/verify_api_key.ts`) and signals-search both check keys against it. Changing the format rotates every partner key at once. **Only the hash reaches the database** — the raw key lives solely in `secrets.yaml` (`global.secrets.apiKeys.*`) and in the caller's own config. Rotation is `UPDATE … WHERE user_id`, keyed per service account, so rotating one service never disturbs another.

**Maintenance window (account cut-over).** The Signals release that moves accounts from `user` to `users` runs as a scheduled downtime: stop every caller (Signals ingress, aggregator api and worker, voice bot, signals-search, and the `campaign-manager-platform-sync` and `s3-export-<instance>` CronJobs), take the snapshot, deploy the release, then start everything again. The migrate hook does the whole cut-over: schema migrations, the account copy (it needs `SIGNALS_PII_KEY`, so the migrate Secret carries it), then the migrations that make account ids uuid and drop `user`. If it refuses (a blocked account or a bad id; it prints ids only), Helm stops the upgrade and the running release is untouched; fix the rows and deploy again. Rollback after a successful hook is the snapshot.

| Service user | Key | Direction |
|---|---|---|
| `aggregator-dpg` | `AGGREGATOR_DPG_API_KEY` | aggregator → signals api |
| `signals-search-client` | `SIGNALS_SEARCH_API_KEY` | signals api → signals-search `/v1/relevance` |
| `raya-voice-bot` | `RAYA_VOICE_BOT_API_KEY` | raya voice bot → signals api |
| `exchange-adapter` | none: Keycloak client `exchange-adapter` | exchange adapter → signals api and search (org and service member only) |

**`exchange-adapter` has no key**: its row has no key setting, so the SQL provisions only its org and service member, which signals-dpg maps the client's token to by slug.

Adding another means touching **four** places or it fails in a confusing way:
1. `charts/api/values.yaml` + umbrella `values.yaml` — declare the key under `secrets.data` (the api `secret.yaml` ranges over the whole map, so it's picked up automatically). To feed it from `secrets.yaml`, also map it in the api `dpg-api.secretData` helper to a `global.secrets.apiKeys.<name>` entry, and add that entry to `deploy/template/secrets.yaml` and the list in `deploy/generate_secrets.sh`.
2. `migrate-env.yaml`'s **`$needed` allowlist** — the migrate-env Secret is a *deny-by-default* subset of `secrets.data`. Miss this and the key is simply absent from the Job's env.
3. `migrate-job.yaml` — the `:?missing` guard and a matching `psql -v`.
4. the SQL — a `set_config(...)` line **outside** the `DO $$…$$` block plus a `VALUES` row. psql's `:'var'` interpolation does not expand inside dollar-quoted strings, which is why the GUC hop exists.

**`RAYA_VOICE_BOT_API_KEY` is not the same credential as `secrets.voiceDpgSignalsSecret`.** Both belong to the same voice bot, but the latter is its `voice-dpg` Keycloak *client-credentials* secret (OIDC token exchange) while this is the *api-key* path. They are generated independently and rotate independently — do not "deduplicate" them.

**Operational note:** the `:?missing` guards make the migrate-job — and therefore the whole `signals` release — fail if a key is absent from the api Secret. So after pulling a change that adds a service apikey, add the new `global.secrets.apiKeys.*` entry to the instance's `secrets.yaml` (copy from `deploy/template/secrets.yaml`) and run `bash generate_secrets.sh` **before** `deploy_signals`.

**Every one of these orgs is `type = 'network_service'`, and that collides with `actingOrgId`.** The org row is inserted with a hardcoded `network_service` type, and because `now()` is *transaction* time and the whole loop is one `DO $$…$$`, all of them share a byte-identical `created_at`. So `SELECT id FROM organization WHERE type='network_service' ORDER BY created_at LIMIT 1` — what `get-signalstack-org-id.sh` used to run, and what several docs told operators to run by hand — is a **tie with no deterministic winner**: a plain `UPDATE organization SET name = name` on any of those rows reorders the heap and flips the answer (verified). The script now filters on `slug` (`ORG_SLUG`, default `aggregator-dpg`, the org `actingOrgId` is defined as). **Adding a service apikey adds another `network_service` org, so never reintroduce a type-only lookup.**

## signals-search-client secret — upgrade order for EXISTING environments

The `signals-search-client` Keycloak client adds ONE new generated secret (`global.secrets.keycloak.signalsSearchClientSecret` == search `KEYCLOAK_CLIENT_SECRET`). The keycloak release (`requireSecret`) and the **search** release (`search.geocode.enabled: true` render guard) both fail until it exists, so on an existing instance, in order: (1) add `signalsSearchClientSecret: ""` under `global.secrets.keycloak` in `secrets.yaml` (copy it from `deploy/template/secrets.yaml`), (2) `bash generate_secrets.sh` to fill it, (3) only then `deploy_keycloak` and `deploy_search`. The geocode vars are rendered on the search API Deployment only, never in the shared ConfigMap: the worker runs the same all-or-none config validation and would crash-loop on a partial set. With `search.secrets.create=false`, the pre-existing Secret must carry `KEYCLOAK_CLIENT_SECRET` or the API pod hits `CreateContainerConfigError` (add the key, or set `search.geocode.enabled=false`).

## aggregator-notify secret — upgrade order for EXISTING environments

The `aggregator-notify` Keycloak client (the aggregator api and worker calling notification-service with `notify:send` only) adds ONE new generated secret, `global.secrets.keycloak.aggregatorNotifySecret`. The keycloak release (`requireSecret` and the render script's `:?` guard) and the aggregator release (`requireSecret`; the api and worker read `NOTIFY_CLIENT_SECRET` through a required `secretKeyRef`) both fail until it exists, so on an existing instance, in order: (1) add `aggregatorNotifySecret: ""` under `global.secrets.keycloak` in `secrets.yaml` (copy it from `deploy/template/secrets.yaml`), (2) `bash generate_secrets.sh` to fill it, (3) only then `deploy_keycloak` (its init Job adds the client and grants the role) and `deploy_aggregator`. If the keycloak release uses `global.existingSecret`, add `AGGREGATOR_NOTIFY_SECRET` (the same value) to that Secret before `deploy_keycloak`, or the Keycloak pod hits `CreateContainerConfigError` and the init Job fails. With `global.existingSecret` on the aggregator release, the pre-created Secret must carry `NOTIFY_CLIENT_SECRET` or the api and worker pods hit `CreateContainerConfigError`.

## Consent config is ConfigMap-delivered (not baked into images)

Consent text/versions ship via ConfigMap so they change with a file edit + rollout, no rebuild. This repo is the downstream sync; canonical content lives in the unified schemas repo `Blue-Dots-Economy/bluedots-schemas` (per-network dirs at the repo root, e.g. `blue_dot/consent.json`, `blue_dot/upsdm/consent.json`), fetched by `deploy_services.sh fetch_app_configs` (`scripts/fetch-configs.sh`) into the instance's `app-configs/` and copied into the charts at deploy. The two charts deliver it differently — a real trap:

- **Signals** — source `helm/signals/charts/api/files/consent/<network>.json` (+ optional brand override `<network>.<brand>.json`), selected by `api.schemas.consentNetwork`/`consentBrand`. `schemas-configmap.yaml` renders `consent.json` next to the network schemas; the api reads it because `CONSENT_CONFIG_SOURCE: local` is pinned in values. It **deep-merges a brand file (partial) over the network default — so both files must be delivered**. A `checksum/schemas` annotation rolls pods on change; missing consent files **fail the template render**.
- **Aggregator** — source `helm/aggregator/files/consent/consent.json`, rendered into a `{release}-consent` ConfigMap, mounted single-file (subPath) into **both web and api** at `/app/config/<network>[/<brand>]/schemas/aggregator/consent.json`. Aggregator brand consent is a **FULL** document (not a partial). **subPath does NOT hot-update** → a consent change needs a rollout restart of web + api.

**Support-email placeholder:** consent JSON ships `__SUPPORT_EMAIL__` in its T&C/Privacy/Grievances copy; both renders substitute it at deploy time via Helm `replace` — signals from `.Values.schemas.consentSupportEmail`, aggregator from `.Values.global.consentSupportEmail`, each defaulting to `hello@bluedotseconomy.org`. **Change the value, never the consent content**, so a brand/network switch keeps the right contact.

## College/institute reference lists — ConfigMap-delivered to BOTH UIs, one region only

The reference-autocomplete picker (schema marker `x-reference-source`) is backed by `colleges-<region>.json`, delivered the same way consent is: fetched by `scripts/fetch-configs.sh` (via `fetch_app_configs`), rendered into a ConfigMap, and mounted **over** the copies baked into the image. Both front-ends now do this, and they are deliberately symmetric:

| | signals | aggregator |
|---|---|---|
| fetched into | `helm/signals/charts/ui/files/reference/` | `helm/aggregator/charts/web/files/reference/` |
| template | `charts/ui/templates/reference-configmap.yaml` | `charts/web/templates/reference-configmap.yaml` |
| mounted at | `/usr/share/nginx/html/reference` (nginx) | `/app/apps/web/public/reference` (Next `public/`) |
| baked fallback under the mount | yes — signals-dpg commits both regions | **none** — aggregator-dpg removed its copies |
| region knob | `ui.runtimeConfig.VITE_COLLEGE_DATASET` | `web.collegeDataset` |
| base-URL knob | `ui.runtimeConfig.VITE_REFERENCE_BASE_URL` | `web.referenceBaseUrl` |
| off switch | `ui.reference.enabled` | `web.reference.enabled` |

**One region, and that is a hard cap, not tidiness.** A ConfigMap is a single etcd object capped at 1 MiB. Minified, `colleges-ka.json` is ~353 KB and `colleges-up.json` ~748 KB — together 1,101,321 B, which the apiserver rejects outright. Both templates minify at render (`fromJson | toJson`, lossless here because the datasets are all strings) and carry a `reference.maxBytes` guard that fails `helm template` with an actionable message rather than letting the apiserver reject the object later.

**Both halves read the same `_college_dataset` anchor** in the instance's `global-values.yaml` (default `ka`), which feeds signals' `VITE_COLLEGE_DATASET` *and* the aggregator's `web.collegeDataset`, *and* is what `fetch-configs.sh` reads to decide which file to pull for each chart. One deployment serves one region on both halves; splitting the anchor would let the aggregator form and the signals app offer different institute lists for the same user.

**Canonical is `Blue-Dots-Economy/bluedots-schemas`, not the app repos.** `app_configs.schemas_repo`/`schemas_ref` in `global-values.yaml` point there, and the file lives at `apps/ui/public/reference/` inside it.

The two charts now differ in what sits *under* the mount, and it changes their failure modes:

- **signals** still mounts over committed copies in signals-dpg, and those have **drifted**: `colleges-ka.json` is 582,461 B there against canonical's 584,776 B (different content). `colleges-up.json` is byte-identical at 1,253,396 B. So a failed mount on signals degrades to a *possibly stale* list — plausible-looking and easy to miss.
- **aggregator** mounts over nothing. aggregator-dpg removed `apps/web/public/reference/` entirely, because that repo's prettier pre-commit hook rewrites any JSON committed there — a byte-faithful copy of canonical was not a state it could hold, which made the "copy the files across verbatim" instruction beside them impossible to follow. The ConfigMap is therefore **load-bearing**: a failed mount shows up as a missing picker and a plain text input, not as wrong data.

The aggregator's shape is the better one — an obvious missing feature beats a silent wrong answer — but it means `web.reference.enabled=false` is not a safe standalone escape hatch there. Pair it with `web.referenceBaseUrl` or accept no list at all.

**Static renders need the off switch.** `helm template` fails on the missing file (`helm lint` only logs it as [INFO] and exits 0 — see the note in `deploy_services.sh`'s `lint`). CI therefore passes `--set ui.reference.enabled=false` for signals and `--set web.reference.enabled=false` for the aggregator in its `helm template` steps. Add a third chart with this pattern and it needs the same flag.

**Aggregator-specific: it is a directory mount, unlike the consent file next to it.** Consent uses `subPath` (single file, because the directory it lands in carries other image-baked files). The reference mount is a whole-directory mount at `/app/apps/web/public/reference`, which is exactly what makes it shadow the baked fallbacks — and it means only the one selected region is reachable while enabled, even though the image contains more. Directory mounts *do* hot-update, but the widget caches per page load, so a `checksum/reference` annotation still rolls the pods.

## Country restriction + boundary — one anchor, a committed ConfigMap (signals-dpg#785)

`_geo_country` in the instance's `global-values.yaml` (ISO alpha-2, `IN` by default) feeds three keys: `api.config.GEOCODING_COUNTRY`, `ui.runtimeConfig.VITE_GEO_COUNTRY` and aggregator `web.geoCountry` (rendered as `GEO_COUNTRY`). Together they restrict the server geocoder and both address search boxes to that country. `""` turns the restriction off everywhere.

The api also rejects a **caller-supplied** coordinate outside the country with `400 LOCATION_OUTSIDE_COUNTRY` (#789). For that it needs the boundary:

- **Committed, not fetched.** Unlike consent or network.json, the boundary is static data, so it lives in this repo at `helm/signals/charts/api/files/geo/<CC>.geojson`. Regenerate it with `scripts/build-geo-boundary.sh <CC>`, which pulls Natural Earth's India point-of-view admin-0 file (public domain; J&K, Ladakh and Arunachal drawn as India), unsimplified, ~150 KB. Simplifying drops Lakshadweep, which is why it isn't simplified. The Natural Earth release is pinned (`NE_VERSION`, currently 5.1.1) and fetched from the tagged GitHub source; `<CC>.source` beside the file records the version and URL it came from. Bump the version deliberately: a new release can move the border line.
- **Delivery.** `templates/geo-boundary-configmap.yaml` renders `{api}-geo-boundary`, which is mounted read-only at `/app/geo`. The chart **derives** `GEOCODING_BOUNDARY_PATH=/app/geo/<CC>.geojson`. Never set that variable by hand: the mount and the path come from the one `dpg-api.geoBoundaryCountry` helper so they cannot disagree. A `checksum/geo-boundary` annotation rolls the api on change, because the file is read once at boot.
- **A country with no committed file fails the render.** This is deliberate. The api itself fails *open* (it warns at boot and skips the check), so a missing file would otherwise mean a check that is configured but silently off. `api.geoBoundary.enabled: false` keeps the geocoder restriction and skips only the boundary check.

## Email and SMS copy live in notification-service

All email and SMS copy (subjects, bodies, DLT template ids, the variable contract) lives in notification-service. NS seeds it from the cluster's catalogues, Signals' `ns-catalogue.json` and aggregator's `ns-catalogue.aggregator.json` (see "NS catalogue rides fetch-configs" above), and live copy is edited through the NS admin API. The signals `-schemas` ConfigMap carries network configs and consent only, and `schemas.consentNetwork`/`consentBrand` select consent only.

Signals authenticates to NS with a bearer token from its Keycloak `signals-api` client (`KEYCLOAK_API_CLIENT_ID`/`KEYCLOAK_API_CLIENT_SECRET`) and posts to `NOTIFICATION_SERVICE_ENDPOINT`. Sender identity is NS's own (`EMAIL_FROM_ADDRESS`/`EMAIL_FROM_NAME`). `fetch-configs.sh signals` clears `charts/api/files/{messages,sms}/` left by earlier deploys, so the chart directory holds only what the current deploy fetched.

Three settings stay one more release, for Signals pods on the previous image during rollout and rollback: NS `internalSecrets` `dpg-api-client` (legacy `/notify`), the matching Signals HMAC pair (`credentials.api.notificationKeyId`/`notificationSecret` → `NOTIFICATION_SERVICE_KEY_ID`/`NOTIFICATION_SERVICE_SECRET`), and `api.config.NOTIFICATION_FROM_EMAIL`. The api reads them through `envFrom` from the shared Secret and ConfigMap, which Helm updates in place, so a previous-image pod that restarts mid-rollout, or a rollback, finds them there. All three leave together with legacy `/notify`.

## `aggregator.config.yaml` is ConfigMap-delivered — fetched, not vendored

Same freshness model as consent and signals' network.json: `scripts/fetch-configs.sh aggregator` (via `fetch_app_configs`, saved in the instance's `app-configs/`) puts it into `helm/aggregator/files/network-config/aggregator.config.yaml` (gitignored), and `templates/network-config-configmap.yaml` renders it into `{release}-network-config`, subPath-mounted into api + worker **over the image-baked copy**. Net effect: update canonical, redeploy, config is live — **no image rebuild**.

**Rendered verbatim.** No placeholder rewriting, no field edits — whatever canonical says is what the pods get. One exception: a non-empty `global.voiceBots` / `global.defaultVoiceBots` replaces `aggregator.voice_bots` / `default_voice_bots` (the two-option QR link's voice-bot numbers, aggregator-dpg#1122), so a deployment can set its own numbers. Only then is the file parsed and re-serialised; comments are dropped, and an unparsable file fails the render. The only runtime override is the network.json URL, supplied as `AGGREGATOR_NETWORK_SOURCE` (below), so the file never needs editing to repoint schemas.

**Its source is independent of the schemas repo.** Consent and network.json come from `bluedots-schemas`; `aggregator.config.yaml` lives in the `aggregator-dpg` `config/` tree. All four parts are set in the `app_configs:` block of `global-values.yaml`:

| flag | `app_configs` key | template value |
|---|---|---|
| `--config-repo` | `aggregator_config_repo` | `Blue-Dots-Economy/aggregator-dpg` |
| `--config-ref` | `aggregator_config_ref` | `main` (pin a tag/SHA for prod) |
| `--config-dir` | `aggregator_config_dir` | `config` (empty = repo root) |
| `--config-file` | `aggregator_config_file` | `aggregator.config.yaml` |

`fetch_app_configs` passes all four from that block, so repointing (e.g. to `bluedots-schemas` once it carries the file) needs no chart change. Only the `<network>[/<brand>]/` path segment is fixed — the app derives its own load path from `AGGREGATOR_NETWORK`/`AGGREGATOR_BRAND`, so the layout must match.

**Mounted into api + worker, not web.** Both run the loader (`apps/worker/src/services/network-config.ts` has five `getNetworkConfig()` call sites incl. `bulk-row-process.ts`). Web reads config through the api's `GET /v1/aggregator-config` and never touches disk.

**The mount path is derived, not chosen.** `resolveConfigPath()` computes `CONFIG_ROOT(/app/config)/<network>[/<brand>]/aggregator.config.yaml`; both deployment templates reproduce that derivation for `mountPath`. Brand is a path **segment**, not a suffix.

**Never set `AGGREGATOR_CONFIG_PATH`.** An explicit value wins over the derivation (`paths.ts:57`), so the mount — which lands at the derived path — would be ignored and the pod would read the baked file. The worker's ConfigMap used to set it while omitting the brand segment, which also split branded deploys: worker on the un-branded config, api (deriving) on the branded one. Commented out in both now.

**Single-file subPath, never a directory mount.** `/app/config/<network>/` also carries `brand.json` (read by the loader as a *sibling*), `keycloak.env`, `bulk-samples/*.csv` and the brand subtree, all from the image. A directory mount shadows every one of them, and a missing `brand.json` degrades *silently*. Consequence: `brand.json` design tokens (palette/typography/logo) still need an image rebuild; only the flat brand fields inside `aggregator.config.yaml` are ConfigMap-editable.

**Why `global.networkConfigDelivery` is a value and not a file-presence check.** `.Files` is chart-scoped, so a subchart cannot see whether the umbrella ConfigMap rendered — the mounts need a value to gate on. It doubles as the bypass for static renders with no fetched file, which is why `deploy_services.sh lint` and the CI helm job pass `--set global.networkConfigDelivery=false`. Setting it false in a real deploy falls back to the image-baked config.

**A change needs a pod restart, and helm won't do it.** subPath mounts don't hot-update, *and* api/worker cache the resolved config in a process-local singleton read once at boot. A config-only change also leaves the Deployment spec untouched, so `helm upgrade` rolls nothing — verified: editing the file leaves all three `checksum/config` annotations byte-identical. Those annotations hash each subchart's *own* configmap, and can't reach an umbrella template. Hence `deploy_aggregator` calls `restart_aggregator_config_consumers` (rollout restart + status wait on api, worker, web) after the upgrade. That function is **deliberately non-fatal**: `deploy_services.sh` runs under `set -euo pipefail` and the call is the last statement in `deploy_aggregator`, so propagating a slow-rollout failure would abort `deploy_all_services` and skip `fix_acme_issuer_uri`, breaking TLS as a side effect. It warns and returns 0; re-run standalone with `bash deploy_services.sh restart_aggregator_config_consumers`. It rolls pods on *every* deploy — the cost of having no usable checksum. Installing Reloader would let it be dropped.

### `AGGREGATOR_NETWORK_SOURCE` — the network.json URL

The aggregator **fetches network.json over HTTPS at boot** and holds it in memory; it is never a file on disk, unlike signals which mounts it at `/app/schemas/<net>.json`. So there is no path and no ConfigMap for it — the URL is the whole interface.

`global.networkSource` builds it, mirroring `fetch-configs.sh`'s signals derivation (`https://raw.githubusercontent.com/<repo>/<ref>/<network>/<file>`), and both api and worker ConfigMaps emit the result. `fetch_app_configs` resolves `app_configs.schemas_ref` to a commit first, fetches every file at that commit and records it in `app-configs/SOURCE`; `deploy_aggregator` passes that repo and commit, so **the two halves cannot resolve different schemas**, even when the branch moves. Pin the ref there, not in `global.networkSource`. `global.networkSource.url` is a full-URL escape hatch for a mirror or internal host.

Two caveats. It **requires aggregator-dpg#513 in the deployed image**; until then nothing reads the var and it is silently inert (the YAML `source` is used). And because the fetch happens from the pod, api/worker need egress to that host, and the last-known-good cache (`dirname(configPath)/.cache`, overridable via `NETWORK_CONFIG_CACHE_DIR`) is per-pod ephemeral — a pod restart during a source outage fails boot.

Once #513 is deployed, canonical can drop `source:` from the YAML entirely (it becomes `.optional()` there), making the env var the single source of truth and turning a missing value into a loud `CONFIG_PARSE_FAILED` instead of a silent fallback.


## Aggregator onboarding modes + Signals hand-off (api-only, CONDITIONAL keys)

`global.onboardingEnabled` → `AGGREGATOR_ONBOARDING_ENABLED` and `global.signalsUiUrls` → `SIGNALS_UI_URLS`, both emitted **only** by `helm/aggregator/charts/api/templates/configmap.yaml` (worker and web read neither, so they do **not** belong in `templates/configmap-global.yaml`). Chart defaults are empty strings.

**These are the only conditionally-rendered keys in that ConfigMap, and that is load-bearing.** `AGGREGATOR_ONBOARDING_ENABLED` is fail-closed in the api: *unset* = all capabilities enabled, *empty string* = **nothing** enabled — every registration mode off, every public-link creation 400s. So the template wraps the key in `{{- if .Values.global.onboardingEnabled }}` and omits it when unconfigured; an unconditional `{{ … | quote }}` on the empty default would render `""` and brick onboarding everywhere the chart lands. aggregator-dpg's `docker-compose.yml` already hit this with `${AGGREGATOR_ONBOARDING_ENABLED:-}` and had to switch to a value-less passthrough. `SIGNALS_UI_URLS` is conditional for consistency (an empty value there is inert, not dangerous). Do not "tidy" either back into an unconditional line.

`signalsUiUrls` is `domain=url` pairs, one per network domain, each pointing at **that domain's own Signals UI login page** (normally `<origin>/auth/login`) — **never** a Keycloak authorization URL, which embeds one-time `state`/PKCE values bound to the browser that generated it and fails for every other user.

## Token `azp` allow-lists — fail-OPEN, the mirror image of the onboarding flag

`global.keycloakAllowedAzp` → `KEYCLOAK_ALLOWED_AZP` and `global.campaignManagerAllowedAzp` → `CAMPAIGN_MANAGER_ALLOWED_AZP`, both emitted **only** by `helm/aggregator/charts/api/templates/configmap.yaml` (web and worker read neither). They client-scope token verification on top of the issuer check: `azp` is the client a token was minted for, so an allow-list stops a token issued to a *different* client in the same shared realm being replayed against this API. The second one **replaces** the first on `/v1/campaign/*` (export, email, voice), scoping those routes to the external `campaign-manager` client.

**They are rendered unconditionally, and that is the opposite of `AGGREGATOR_ONBOARDING_ENABLED` two sections up — deliberately.** `assertAllowedAzp` returns early on an empty list (`if (allow.length === 0) return; // gate disabled when unconfigured`), so these are **fail-open**: a blank value silently *removes* the check rather than denying everything. An omitted-when-empty conditional would therefore be the dangerous choice here, which is why both carry real defaults in `helm/aggregator/values.yaml` instead of empty strings. The onboarding flag is fail-*closed* and must be omitted. Two adjacent keys, opposite treatment, for opposite reasons — don't "make them consistent".

`campaignManagerAllowedAzp` cannot un-gate even if blanked (the app falls back to the literal `campaign-manager` rather than returning an empty list, precisely because that route is the most sensitive). It is still set explicitly so the deployed value is visible in the rendered ConfigMap instead of implied by whichever image tag is running. `keycloakAllowedAzp`'s three ids — `aggregator-portal`, `aggregator-api`, `aggregator-bff` — are the clients the shared realm defines for this DPG; rename one there without updating this list and every exchange fails closed with `AzpNotAllowedError`.

## `RAYA_*` — the two keys that crash the worker when rendered EMPTY

The outbound leg of the campaign voice channel (worker → Raya's hosted API). Both are **worker-only**; the api submits voice jobs but never dials out, so neither belongs in `templates/configmap-global.yaml`.

**Empty is not the same as absent for either of these, and getting it wrong takes down the whole worker — every queue, not just voice.** The worker validates its entire env through one `ConfigSchema.parse(process.env)` at boot:

- `RAYA_BASE_URL: z.string().url().default('https://v1.getraya.app/api')` — `.default()` applies only to an **absent** key, and `""` is not a valid URL. So `global.rayaBaseUrl` is rendered **conditionally** in `charts/worker/templates/configmap.yaml`; omitting the key is what lets the app default apply. Set it only for a non-prod Raya.
- `RAYA_API_KEY: z.string().min(1).optional()` — `.optional()` admits `undefined` but **not** `""`. So `templates/secrets.yaml` renders this key **conditionally** (`{{- with .Values.secrets.rayaApiKey }}`), the only conditional key in that Secret. Every other key there is safe to write empty because its consumer reads `""` as "feature off"; this one is not.

The worker deployment's `secretKeyRef` carries `optional: true`, and **that only covers a key ABSENT from the Secret, never one present-and-empty** — so the `with` guard in the Secret and the `optional: true` in the deployment are a pair and must change together. Unset is the correct "no Raya configured" state: the provider asserts the key **lazily**, so voice jobs still accept with `202` and fail at dispatch with a named `ConfigError` while every other queue runs normally.

`secrets.rayaApiKey` comes from `global.secrets.raya.apiKey` in `secrets.yaml`. Nothing generates it and the template ships `UPDATE_THIS_VALUE`, which the Secret template treats exactly like empty, so the key is omitted until a deployment actually enables voice (enter the real key, or use `--set secrets.rayaApiKey=…`, or a pre-created `global.existingSecret` carrying a `RAYA_API_KEY` key).

**`RAYA_API_KEY` is not signals' `RAYA_VOICE_BOT_API_KEY`.** That one is *inbound* (the raya bot → the signals api, an `x-api-key` seeded into signals' `apikey` table, generated by `generate_secrets.sh`), and neither is `secrets.voiceDpgSignalsSecret`, the same bot's Keycloak client-credentials secret. Three separate values for one vendor, each independently rotatable — see *Service apikeys* above.

## Aggregator RBAC — Envoy + OPA edge

`aggregator-api.rbac.mode` (`off` | `log` | `enforce`, default `off`) is the api's `RBAC_MODE`, one switch for the api and its edge. With `off` the pod is the api alone, as before (`HOST=0.0.0.0`, `httpGet` probes, the Service on the api's port), so any api image deploys. With `log` or `enforce`, route permissions are decided by an **edge in the api pod**, not by the api (aggregator-dpg `docs/rbac/rbac-edge-enforcement.md`): every request reaches an Envoy sidecar first, Envoy asks the OPA sidecar whether the caller's token `roles` grant the route's permission, and only an allowed request reaches the api. Those pods get an `edge-init` init container and two **native sidecars** (`restartPolicy: Always`, so the api starts only after both are up). Plan and rollout: `docs/aggregator-rbac-opa-plan.md`.

- **`log` still refuses some requests.** It only records a missing route permission, but Envoy is in front of every request: a bad or expired token gets 401, and every request, public ones included, is refused while OPA cannot answer or Keycloak's signing keys cannot be fetched.
- **Kubernetes 1.32 or later** (`log`, `enforce`): the Service's named `targetPort: http` must resolve to the Envoy sidecar's port, which Kubernetes does for native sidecars only from 1.32. The EKS template runs 1.35; older clusters are not supported.
- **Move the mode and the api tag together.** The template keeps `off` while its api tag predates the policy files; an environment switches to `log` in the same change that moves its api tag to a release with aggregator-dpg #910.

- **With the edge on, the image must ship the policy and the Envoy template.** `edge-init` (the api image, `files/edge-init.js`) copies `rbac.rego`, `edge.rego` and `edge/routes.json` out of `/app/policy/rbac`, and fills in `/app/policy/envoy/envoy.yaml`. An api image without them fails the init container and the pod never starts; deploy only a build that has them (aggregator-dpg #910).
- **Nothing reaches the api around Envoy.** The api binds `127.0.0.1` (`HOST`), and the Service's `targetPort: http` is Envoy's port (`rbac.envoy.port`, 8000). Kong and the web BFF (`http://<release>-api:4000`) need no change. The api's probes are `exec node fetch` on loopback: an `httpGet` cannot reach `127.0.0.1`, and probing through Envoy would restart the api whenever OPA is down.
- **Envoy and OPA are reachable only from inside the pod**, apart from Envoy's listener. Envoy's admin port is on `127.0.0.1` (the kubelet checks the listener with `tcpSocket`). OPA's REST API (`127.0.0.1:8181`) and the ext_authz gRPC check (`127.0.0.1:9191`, `files/opa-config.yaml`) are loopback-only; the kubelet probes `/health` on the diagnostic port `8282`. `--authorization=basic` with `files/opa-authz.rego` allows only the api's two decision queries, its catalogue push (`PUT /v1/data/catalogue`) and `GET /health`, so nothing can read or replace policies. Telemetry and decision logs are off (the decision input carries the token's personal data).
- **The edge's issuer is the public one** (`aggregator.oidcIssuer`, the same base as the api's `KEYCLOAK_URL`); its signing keys come from Keycloak inside the cluster (`aggregator.keycloakInternalUrl`). Envoy starts without waiting for Keycloak's DNS; until it resolves, a request with a token is refused.
- **OPA is this repo's own image** (`opa-envoy`, `dockerfiles/opa-envoy`): the DHI OPA base with the upstream Envoy-plugin `opa` binary of the same version, because DHI has no Envoy-plugin variant. Built by `.github/workflows/build-opa-envoy-image.yml` on a merged change to its files, a release tag or by hand; tagged with the OPA version (the chart default, moved by each rebuild) and `sha-<commit>` (fixed, for a pin). **Envoy is a Docker Hardened Image** (`dhi/envoy`, on the DHI mirror). Both run as the pod's uid 1000. CI renders the aggregator chart with `rbac.mode=log`, so the image checks cover the sidecars.
- **`OPA_URL` is `127.0.0.1`, not `localhost`.** Node may resolve `localhost` to `::1`, which the sidecar does not listen on.
- **Built-in roles come from the api's database** (migration 0031); there is no `rbac.yaml` override any more. Custom roles live only in the database.
- **`rbac.catalogueRefreshMs`** (default 30 000) is how often each replica reloads roles from the database and re-publishes them to OPA (`RBAC_CATALOGUE_REFRESH_MS`); a restarted OPA refuses permission routes until the next publish.
- **Fail closed.** OPA down refuses every request at the edge, public ones included; the liveness probe restarts it.
- **The `roles` claim.** The deployment realm declares `roles` admin-only and maps it, multivalued, into the access token (`helm/keycloak/files/apply-user-profile.sh`, on every Keycloak boot). The api keeps it in step with its database; without it every user lacks every permission at the edge.

## Owner self-add mode

`aggregator-api.ownerSelfAddMode` (`owner` | `auto` | `off`, default `auto`) is the api's `OWNER_SELF_ADD_MODE` (aggregator-dpg#1165): how an organisation owner joins their own team. `owner` shows the "Add myself to My Team" button, `auto` adds the owner when they register the organisation, `off` hides the button. Only the api reads it; the web takes the mode from the api's `/v1/aggregator-config`. Any other value fails the render. A change needs an api restart, which `helm upgrade` does because the api ConfigMap checksum changes.

## Org hierarchy flag

`global.orgHierarchyEnabled` (in `global-values.yaml`, default `true`) is emitted as `ORG_HIERARCHY_ENABLED` to the aggregator **web + api** pods via their ConfigMaps (`helm/aggregator/charts/{web,api}/templates/configmap.yaml`). The aggregator chart's `values.yaml` defaults it to `true`; set it once in `global-values.yaml` so web and api always agree.

## Shared Redis runs `noeviction`, not `allkeys-lru`

The single shared Redis (`common-services/values.yaml`, `redis.commonConfiguration`) backs **BullMQ job/queue state** and **Kong rate-limit counters** — not a disposable cache. Its `maxmemory-policy` is **`noeviction`** on purpose: `allkeys-lru` would silently evict live jobs and rate-limit counters under memory pressure (rate-limiting then fails *open*). With `noeviction` a full instance fails writes loudly instead. Two things follow: (1) every producer must bound its own keys — the Signals item-events stream is trimmed with `XADD MAXLEN` (`INGEST_STREAM_MAXLEN`); (2) `maxmemory` (512mb) must stay **below** the container memory limit in the instance's `global-resources.yaml` (1Gi) so there's headroom before the pod OOMs. `replica.replicaCount` is `0` in the shared default because the 1-node dev cluster can't schedule a second pod — **prod deployment branches should set it ≥ 1** (noeviction makes a lost master more disruptive).

## Image pull secrets

Each image in the instance's `global-images.yaml` carries `imagePullSecret: {private, name}`, with `name` from the `_image_pull_secret` anchor; every chart's `<chart>.imagePullSecrets` helper adds the Secret to the pod only when `private: true` (default `false`, anonymous pull). Postgres/Redis are Bitnami charts and keep their own `image.pullSecrets` list. `deploy_services.sh create_image_pull_secret [<user> <pat> <namespace> <secret-name>]` creates the Secret; with no arguments it reads `ghcr_username` / `ghcr_pat` from `secrets.yaml` and writes the `_image_pull_secret` name into every existing app namespace. **Never commit a PAT.**

Some defaults used to point at a personal Docker Hub namespace (`vinodbbhorge/*`), which meant a fresh environment could deploy an artifact built outside the org; those are gone. That does not mean every rendered image lives under `ghcr.io/blue-dots-economy/*` — official upstream images with no DHI equivalent (`kong:3.9`, `postgres:16-alpine` in the signals migrate Job, `alpine:3.20` in keycloak's kc-init, `alpine/socat` in rds-relay) are legitimate and stay non-org. What CI actually enforces, across the charts it renders: every rendered image is either on the `dhi/*` GHCR mirror, one of our own app images (already built from a DHI base in their own repo's CI — a separate provenance chain this check doesn't police), or explicitly exempted with a reason in `.github/dhi-exempt-images.txt`.

## Exchange layer (`helm/exchange`, `helm/openbao`, `helm/external-secrets`)

Three releases deployed by `deploy_services.sh deploy_exchange_layer` after search, only when `_exchange_enabled` is true; `helm/exchange/README.md` has the first-install steps and operator commands. The traps:

- **`_exchange_id` is the front door's public host *and* the key path *and* the identity peers admit.** No chart default; `configure_exchange_vault` refuses the template placeholder.
- **OpenBao's first bring-up and the exchange's AppRole credentials both need the root token, once, by hand.** `deploy_services.sh` refuses both on a CI runner, where the unseal key, root token and recovery keys would be lost with the job. OpenBao's policy names use the instance folder name (`OPENBAO_ENV`), so renaming the folder needs `OPENBAO_ENV` set to the old name.
- **The keygen Job is a pre-install/pre-upgrade hook**, the opposite of the keycloak deadlock above: `--wait` waits for the adapter before post hooks run.
- **The adapter is one replica, Recreate, by design** (its sync job schedules in-process); the chart refuses another count.
- **Everything reads OpenBao over TLS** with the CA copied into `exchange/openbao-ca` on every deploy. The toolbox's `SSL_CERT_FILE` is system roots *plus* that CA: Python trusts only that file once it is set, and peers use public certificates.
- **External Secrets runs without its admission webhook and cert-controller** (`webhook.create`, `certController.create` and `crds.conversion.enabled` all false): the cert-controller needs cluster-wide write on Secrets and webhook configurations, and everything here is written as `v1beta1`, so no conversion is needed. Turning the webhook back on needs conversion back on too. **The controller is scoped to the `exchange` namespace** (`scopedNamespace`, `scopedRBAC`, cluster-store reconcilers off): its Secret and token rights are a Role there, not a ClusterRole, so the store is a `SecretStore` in `exchange` (helm/openbao values) and OpenBao's `external-secrets` role is bound to the `external-secrets` ServiceAccount in `exchange`. **OpenBao runs with a read-only root file system**; its start command copies the config into `/tmp`, so the `tmp` emptyDir must stay. The StatefulSet is `OnDelete`: an existing pod picks this up only when deleted.
- **Only the contract paths are public**, on the exchange host: `/.well-known/`, `/schemas/`, `/mappings/`, and the signed message paths (`/discover`, `/confirm`, `/on_status`, `/update`, `/cancel`, `/exchange/v1/handshake/{request,accepted,withdrawn}`; 308, because they are POSTs). The signals API hosts' three action paths go to the adapter (`templates/actions-ingress.yaml`). Don't expose the adapter's caller, `/crawl/` or the Operator APIs.
- **The adapter runs in the exchange pod with the front door** (`exchange-adapter.deployment.enabled: false`; the adapter Service selects that pod through `podSelector`): they share the ReadWriteOnce volume the adapter publishes into. The pod runs as uid 65532 (nginx as 101), so the adapter can rewrite what `exchange-init` wrote.

## Pod securityContexts + NetworkPolicies (#1.12)

**securityContexts.** The signals `api`/`ui`/`notification-service` subcharts already ship `podSecurityContext:`+`securityContext:` defaults wired via `toYaml` in their deployments. #1.12 extended the same per-subchart convention to the workloads that lacked it: aggregator `api`/`web`/`worker` and the `search` release (api+worker) get the node-app baseline (`runAsNonRoot`, `runAsUser: 1000`, `fsGroup: 1000`, drop ALL caps, `allowPrivilegeEscalation: false`); the TEI `search-embeddings` containers and the `keycloak` container get container-only hardening (drop ALL + no privilege escalation, **no forced uid** — TEI keeps its baked-cache user, keycloak keeps its pod-level `fsGroup: 0`). Override per-service in the subchart/umbrella values if an image needs root (cf. the signals `ui` nginx exception).

**NetworkPolicies.** `networkPolicy.enabled` (umbrella values for both `signals` and `aggregator`; **default OFF**) renders `templates/networkpolicy.yaml` — an **Ingress-only** policy selecting all pods in the namespace, allowing connections only from the same namespace + `networkPolicy.allowedFromNamespaces` (matched on the built-in `kubernetes.io/metadata.name` label). Egress is intentionally unrestricted (keeps cross-namespace DB/Redis/Keycloak/DNS working without a second policy). It's default-off and opt-in because `allowedFromNamespaces` can only be validated by enabling the policy on a test cluster and checking that traffic still flows: CI renders the charts with the policy off, and `deploy_services.sh dry_run` applies nothing — **validate `allowedFromNamespaces` against your topology before enabling** (e.g. `aggregator` must stay listed for signals, since aggregator-dpg calls the signals API, and so must `bd-discover`, since search geocodes through it; `common-services` must stay listed everywhere, as Kong proxies public traffic from there). Mirrors the existing `common-services` DB-ingress policy pattern.

## Aggregator mandatory-secret guard

`helm/aggregator/templates/secrets.yaml` renders the mandatory credentials (postgres/redis passwords, Keycloak admin + client secrets, `APPROVAL_TOKEN_SECRET`, `SESSION_KEY`, `NOTIFY_CLIENT_SECRET`) through the `aggregator.requireSecret` helper, which **fails the render** if a value is empty or still a `change-me` placeholder — so the platform can't deploy on a well-known default. Real deploys pass real values from `secrets.yaml` via `-f`, so the guard is transparent there. It fires on **any** render, though — including `helm lint`/`helm template` with chart defaults — so static checks that have no real creds skip the secret block with `--set global.existingSecret=<placeholder>` (this is what `deploy_services.sh lint` does, and what the CI `helm` job passes for the aggregator chart). Setting `global.existingSecret` to a real pre-created Secret also bypasses the guard by design.

## Instance-upgrade Job (existing-instance DB + Keycloak migration)

`helm/aggregator/charts/api/templates/job-instance-upgrade.yaml` is an **on-demand, off-by-default** Job (`instanceUpgrade.enabled`, chart default `false`) that migrates an **existing** aggregator instance's database and Keycloak state up to the deployed image's release, by running the API image's own tool (`node dist/tools/instance-upgrade.js <subcommand>`). Fresh installs don't need it — boot migrations handle an empty database; this is only for an instance that predates the user & org refactor (migration 0022 onward). The subcommand + flags come from `instanceUpgrade.args` (e.g. `["check"]`, `["run","--snapshot-taken","<id>"]`, or the whole resumable sequence `["run-all","--snapshot-taken","<id>"]`). The full procedure and go/no-go checks are the aggregator-dpg runbook (`docs/user-org-migration-runbook.md`), not here.

Because the api subchart is **aliased `aggregator-api`** in the umbrella `Chart.yaml`, the override keys are `aggregator-api.instanceUpgrade.*` (not `api.*`) and `--show-only charts/aggregator-api/templates/job-instance-upgrade.yaml`. Getting the alias wrong renders zero objects with no error.

Three things make it behave exactly like the running API, and all three are deliberate:

- **It reuses the existing ConfigMaps and Secret — it creates none of its own.** Env comes from the same `api.envFrom` / `api.env` template helpers the Deployment uses (extracted into `_helpers.tpl` so the two can't drift): the umbrella `{release}-global` and the api app ConfigMaps via `envFrom`, and the shared Secret via `secretKeyRef`. So the online steps (`enrich` / `enable-owners`) get the same Keycloak admin URL/secret, `AGGREGATOR_NETWORK` and database wiring as the API.
- **It mounts the same config volumes.** The tool calls `getNetworkConfig()` in the online steps, which reads the deployed `aggregator.config.yaml` from the umbrella `{release}-network-config` ConfigMap (and `{release}-consent`), subPath-mounted at the loader's derived path — the identical derivation the Deployment uses. Without these mounts the Job would read the **image-baked** config instead of the deployed one, so they are not optional; the network-config mount is gated on `global.networkConfigDelivery` exactly like the Deployment's.
- **Its pod carries `app.kubernetes.io/component: instance-upgrade`, not `api`** (helpers `api.jobLabels` / `api.jobSelectorLabels`). The api Service selects on `component: api`, so a shared label would route live API traffic to the migration pod mid-run. Keep the component distinct.

Run-once semantics: `backoffLimit: 0`, `restartPolicy: Never`, `ttlSecondsAfterFinished` (default 1 day) so the finished Job cleans itself up. `instanceUpgrade.databaseUrl` is an optional direct-primary `DATABASE_URL` override (the tool's `run` / `data` need a single session, not a pooled connection); blank uses the API's own `DATABASE_URL`. The operator still owns the snapshot, scaling the app to 0, and rolling the new image — the Job does only the migration.

## Signals OPA sidecar (signals-dpg#1022)

`api.opa.enabled` (default `false`) adds an OPA native sidecar to the Signals api pod and sets `OPA_URL` / `OPA_TIMEOUT_MS`. Details and deploy order: `helm/signals/README.md` → *OPA sidecar*. Gotchas:

- **The token URL is Keycloak's public issuer (`KEYCLOAK_BASE_URL`), not the in-cluster one.** OPA's `oauth2` client refuses a non-https `token_url`, and `KEYCLOAK_INTERNAL_BASE_URL` is plain http. Tokens are therefore fetched through the public Keycloak host (hairpin through Kong); `api.opa.tokenUrl` (https only, render fails otherwise) overrides it for clusters that cannot reach their own public host.
- **Readiness is plain `/health`, not `/health?bundles`.** OPA is a native sidecar, so its readiness counts toward the pod's: `?bundles` would keep the whole Signals api out of its Service until aggregator serves the bundle (signals deploys before aggregator), blocking all traffic. Without a bundle, Signals refuses only forwarded calls (`503 PERMISSIONS_UNAVAILABLE`).
- **`KEYCLOAK_FORWARDED_CLIENTS` with the sidecar off fails the render**, mirroring the app's startup refusal.
- Secrets reach OPA through env (`KEYCLOAK_API_CLIENT_SECRET` from the api Secret) and OPA's `${VAR}` substitution in `files/opa-config.yaml`; the ConfigMap holds no secret.
