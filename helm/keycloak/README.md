# keycloak

Helm chart for the **shared Keycloak** used by both Blue Dots apps (Signals and the aggregator). One Keycloak, one realm, and the clients of both apps live in it. It also reconciles the realm contents on every deploy and sets up OTP login.

It is a release of its own (`keycloak`) but runs in the `common-services` namespace. It must stay separate from the common-services release: the `keycloak` database is created by a post-install hook there, and a Keycloak inside that release would wait on a database that never appears.

| Piece | Purpose |
|---|---|
| Umbrella (`keycloak-platform`) | The release Secret, shared config, and the init Job that reconciles the realm (clients, user profile, portal gate, sign-out URLs). |
| `charts/keycloak` | The Keycloak Deployment, Service, ingresses (Kong), HSTS and rate-limit plugins, and the realm file. |

## Before you configure

- The `common-services` release is deployed first. It creates the `keycloak` database and the Postgres role.
- Redis from `common-services` (the login rate limit stores its counters there).
- DNS for the host Keycloak is served on, pointing at the Kong load balancer.
- An SMTP mailbox, and an SMS vendor account if OTP login by phone is used.
- With `keycloak.smsProvider` or `keycloak.otpEmailProvider` set to `http`, OTPs are sent through `notification-service`; deploy it right after Keycloak (`deploy_all_services` does).

## How to configure

Defaults are in `values.yaml` and `charts/keycloak/values.yaml`. Do not edit them. In your instance folder (`deploy/<name>-cluster/`) set:

- `global-values.yaml`: hosts, realm, SMTP anchors (the `_anchor` block at the top).
- `keycloak-overrides.yaml`: OTP transport, ingress and TLS.
- `secrets.yaml`: every secret. Empty values are filled by `bash generate_secrets.sh`; `UPDATE_THIS_VALUE` ones are typed by hand.
- `global-images.yaml`: the `keycloak` image tag.

Deploy from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_keycloak
```

The files are layered in this order, later wins: `global-resources.yaml`, `global-images.yaml`, `global-values.yaml`, `keycloak-overrides.yaml`, `cloud-values.yaml`, `secrets.yaml`.

## Values to fill in

### Realm and hosts (`global`, in `global-values.yaml`)

| Key | What it is | Default / example |
|---|---|---|
| `global.keycloakRealm` | Realm name. Required, no default. Keycloak, aggregator and Signals must use the same value. Changing it on a live instance logs everyone out. | `""`; template sets `bluedots` via `_keycloak_realm` |
| `global.publicHost` | Aggregator host. Used for the aggregator's redirect URIs and as Keycloak's host when `global.keycloak.host` is empty. | `aggregator.example.com`; set via `_aggregator_host` |
| `global.keycloak.host` | Keycloak's own host and token issuer. Empty means it shares the aggregator host under `/auth`. Changing it logs everyone out; deploy keycloak, aggregator and Signals together. | `""`; set via `_auth_host` |
| `global.publicHosts` | Hostnames Signals is served on (a list). Built into the Signals UI redirect and logout allow-lists. | `[]`; set via `_signals_public_hosts` |
| `global.publicProtocol` | Scheme used to build URLs. | `https` |
| `keycloak.campaignManagerRedirectUris` | Comma-separated Campaign Manager callback URLs, matched exactly. The deploy fails while it is empty. | `""`; set via `_campaign_manager_redirect_uris` |
| `keycloak.phoneCountries` | Country codes for phone login; the first country is the default for numbers typed without a code. Must start with a two-letter country. | `""` (India); set via `_phone_countries` |
| `keycloak.signalsOrigins` | Explicit Signals origins. Leave empty to derive them from `global.publicHosts`. | `[]` |
| `keycloak.brandLongName` | Realm display name. | `Blue Dots` |
| `postgres.username`, `postgres.database` | Database login. New clusters use `keycloak`. An older cluster where the database is still owned by `aggregator` sets `aggregator`. | `keycloak`, `keycloak` |

### Ingress and TLS (`keycloak-overrides.yaml`)

| Key | What it is | Default / example |
|---|---|---|
| `keycloak.ingress.enabled`, `.className` | Expose Keycloak at `/auth` through Kong. | `false` in chart; template sets `true`, `kong` |
| `keycloak.ingress.tls.enabled` | Leave `false` while Keycloak shares the aggregator host. Set `true` only with a dedicated `_auth_host`. | `false` |
| `keycloak.ingress.annotations` | Add `cert-manager.io/cluster-issuer: letsencrypt-prod` together with `tls.enabled: true`. | `{}` |
| `keycloak.ingress.forceSSLRedirect`, `.httpsRedirectStatusCode` | Redirect plain http to https. Code must be one of 426, 301, 302, 307, 308. | `true`, `308` |
| `keycloak.ingress.hsts.enabled` | HSTS header from Kong. | `true` |
| `keycloak.loginRateLimit.enabled`, `.minute` | Per-IP login limit. The `minute` value comes from `global.otpRateLimit.aggregatorMinute` when set. | `true`, `20` |

A port-forward to Keycloak returns `403 HTTPS required`; this is expected, because only private in-cluster callers may use plain http.

### Admin console block

| Key | What it is | Default |
|---|---|---|
| `global.adminConsoleBlock.enabled` | Returns 403 for `/auth/admin/master/console` on the public ingress. The admin API keeps working. Open the console by `kubectl port-forward`. | `false` |

### OTP and SMS (`keycloak-overrides.yaml`)

| Key | What it is | Default / example |
|---|---|---|
| `keycloak.smsProvider` | How the phone OTP is sent: `log` (sends nothing), `twilio`, `sns`, `msg91` or `http` (via notification-service, preferred). | `log`; template sets `msg91` |
| `keycloak.otpEmailProvider` | Email OTP: `smtp` or `http`. Any other value stops the render. | `smtp` |
| `keycloak.msg91TemplateId`, `.msg91OtpVarName` | MSG91 template. The id comes from `global.secrets.msg91.templateId` when set. | `""`, `""` |
| `keycloak.smsHttp.url` | notification-service address. Empty uses `notificationRelease` in `notificationNamespace`. | `""` |
| `keycloak.smsHttp.templateId`, `.otpVarName` | Template and variable sent to notification-service. | `login_otp`, `message` |
| `keycloak.smsHttp.clientApps` | `<client>=<app>` pairs, comma-separated, to send per-app sign-in and sign-up templates. Empty keeps `login_otp`. | `""` |
| `keycloak.smsHttp.signinNeedsPhoneVerifiedApps` | Apps whose sign-in is decided on the phone alone. | `""` |
| `keycloak.smsHttp.keyId`, `.timeoutMs` | Signing key id and request timeout. | `keycloak`, `5000` |
| `keycloak.optimized` | Keep `false`: the image's persisted build does not carry the SMS option, and `true` makes Keycloak exit at start. | `false` |

With `smsProvider` or `otpEmailProvider` set to `http`, the secret `global.secrets.notification.keycloakSecret` must be set. The render fails without it. It must match the `keycloak` entry in the notification-service signing keys.

### SMTP (`global-values.yaml` and `keycloak-overrides.yaml`)

| Key | What it is | Default |
|---|---|---|
| `smtp.SMTP_HOST`, `.SMTP_PORT` | Mail relay. | `smtp.example.com`, `"587"`; set via `_smtp_host`, `_smtp_port` |
| `smtp.SMTP_FROM`, `.SMTP_FROM_DISPLAY` | Sender address and name. | set via `_smtp_user`, `_smtp_from_display` |
| `smtp.SMTP_SECURE`, `.SMTP_STARTTLS`, `.SMTP_AUTH` | Port 587 uses STARTTLS, so keep `SMTP_SECURE` `"false"`. | `"false"`, `"true"`, `"true"` |

### Secrets (`secrets.yaml`, under `global.secrets`)

All of these must be non-empty (the render fails on empty or `change-me`) unless `global.existingSecret` names a Secret you created yourself.

| Key | What it is |
|---|---|
| `keycloak.bootstrapAdminPassword` | Keycloak admin password. |
| `postgres.keycloakPassword` | Password of the Keycloak database role. Must equal the one `common-services` uses. |
| `keycloak.adminClientSecret`, `.oidcClientSecret` | Aggregator client secrets. |
| `keycloak.signalsApiClientSecret` | Must equal Signals' `KEYCLOAK_API_CLIENT_SECRET`. |
| `keycloak.signalstackClientSecret`, `.voiceDpgSignalsSecret`, `.campaignManagerClientSecret` | Service-client secrets. |
| `keycloak.signalsSearchClientSecret` | Must equal search's `KEYCLOAK_CLIENT_SECRET`. |
| `keycloak.exchangeAdapterClientSecret` | Client `exchange-adapter`: the exchange adapter's token for signals and search (the exchange chart reads the same key). |
| `voiceClients.<client id>` | One entry per voice bot. See [Voice bots](#voice-bots). |
| `keycloak.aggregatorNotifySecret` | Secret of the `aggregator-notify` client. The aggregator chart reads the same key as `NOTIFY_CLIENT_SECRET`. |
| `smtp.user`, `smtp.password` | Mailbox login. Optional under SES. |
| `msg91.authKey` | MSG91 key, used when `smsProvider` is `msg91`. |
| `notification.keycloakSecret` | Signing secret for `http` OTP. |

#### Voice bots

Each voice bot has its own Keycloak client. List it in `secrets.yaml`, run `generate_secrets.sh` to fill the secret, then deploy `keycloak` and `signals`:

```yaml
global:
  secrets:
    voiceClients:
      voice-raya: ""
```

- The id is `voice-<bot>`, in lower-case letters, digits and hyphens. `voice-dpg` is taken.
- The key to give the bot is `<client id>.<secret>`, sent as `X-API-Key`. It works on the Signals voice routes only.
- The Signals chart adds the same ids to `VOICE_CLIENT_IDS`.
- **To stop a bot**, turn its client off in the Keycloak admin console. Signals refuses it within 5 minutes, and a later deploy does not turn it back on. Removing the entry alone leaves the client in Keycloak, though Signals refuses it once deployed.
- **To change a key**, add a second client (`voice-raya-2`), move the bot, then turn off the first. Editing the secret here does nothing: a deploy never changes a client that exists.

Twilio (`secrets.twilioAccountSid`, `.twilioAuthToken`, `.twilioFromNumber`) and AWS keys for `sns` (`secrets.awsAccessKeyId`, `.awsSecretAccessKey`; leave empty under IRSA) are plain chart values, not read from `global.secrets`.
