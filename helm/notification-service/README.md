# notification-service

Helm chart for **notification-service (NS)**, the service that sends email and SMS for Blue Dots: login OTPs, welcome messages and event notifications. Signals and Keycloak call it over HTTP.

It is a release of its own (`notification-service`) in the `bd-notifications` namespace. The chart wraps one subchart under the alias `notification-service`, so every value below goes under a `notification-service:` key in your values files.

## Before you configure

- The `common-services` release is deployed. It creates the `notification` database and role, and runs Redis.
- A mail transport: an SMTP mailbox, or an SES identity.
- An SMS vendor account (MSG91, Pinnacle or Muzztech) if SMS is used.
- Keycloak is deployed. NS checks bearer tokens against its realm when `global.keycloakRealm` and a public host are set.
- The Prometheus operator CRDs (`deploy_notification_service` applies them first). On a cluster without monitoring, set `notification-service.metrics.serviceMonitor.enabled` and `.prometheusRule.enabled` to `false`.
- The catalogue file from the schemas repo (see Catalogue below).

## How to configure

Defaults are in `charts/notification-service/values.yaml`. Do not edit it. In your instance folder (`deploy/<name>-cluster/`) set:

- `global-values.yaml`: SMTP anchors and `notification-service.config` (the `_anchor` block at the top).
- `notification-service-overrides.yaml`: SMS vendor and SMTP security.
- `secrets.yaml`: passwords, vendor keys and signing secrets.
- `global-images.yaml`: the image tag. `global-resources.yaml`: replicas and autoscaling.
- `pinnacle-templates.yaml` (optional): Pinnacle event templates; copy it from `pinnacle-templates.example.yaml`.

Deploy from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_notification_service
```

The files are layered in this order, later wins: `global-resources.yaml`, `global-images.yaml`, `global-values.yaml`, `notification-service-overrides.yaml`, `cloud-values.yaml`, `secrets.yaml`, then `pinnacle-templates.yaml` if it exists.

## Values to fill in

### SMS vendor (`notification-service.config`)

| Key | What it is | Default / example |
|---|---|---|
| `SMS_PROVIDER` | One vendor per deployment: `msg91`, `pinnacle` or `muzztech`. Any other value crashes the whole service at start, email included. | `msg91` |
| `SMS_LOGIN_OTP_BODY` | Login OTP text for vendors that cannot render it. Must match the DLT-approved text exactly. Comes from `global.secrets.pinnacle.loginOtpBody`. | `""` |
| `PINNACLE_SENDER_ID`, `PINNACLE_DLT_ENTITY_ID`, `PINNACLE_LOGIN_OTP_TEMPLATE_ID` | Pinnacle DLT settings. Come from `global.secrets.pinnacle.senderId`, `.dltEntityId`, `.loginOtpTemplateId`. | `""` |
| `PINNACLE_DLT_HEADER_ID`, `PINNACLE_DLT_TAG_ID`, `PINNACLE_TMID` | Optional Pinnacle ids. | `""` |
| `MUZZTECH_SENDER_NAME` | Muzztech sender when a template has none. From `global.secrets.muzztech.senderName`. | `""` |
| `PINNACLE_TEMPLATE_{SIGNALS,AGGREGATOR}_{SIGNIN,SIGNUP}_OTP` | One JSON template row each for per-app OTP. Blank means not declared. | `""` |
| `MSG91_TEMPLATE_{SIGNALS,AGGREGATOR}_{SIGNIN,SIGNUP}_OTP`, `MSG91_TEMPLATE_LOGIN_OTP` | Same, for MSG91. | `""` |
| `pinnacleTemplates` | List of Pinnacle event-template rows. Put them in `pinnacle-templates.yaml`. NS inserts only rows it does not have, so have the file in place before the first deploy; later edits go through the NS admin API. | `[]` |

The MSG91 login template id is `global.secrets.msg91.templateId`; it lands in `SMS_LOGIN_OTP_TEMPLATE_ID`. Set it before the first deploy. Keep unused vendor values empty, not `UPDATE_THIS_VALUE`: a placeholder is sent as message text.

### SMTP and email identity (`notification-service.config`)

| Key | What it is | Default / example |
|---|---|---|
| `SMTP_HOST`, `SMTP_PORT` | Mail relay. Set from `_smtp_host`, `_smtp_port`. The render fails with neither this nor `SMTP_AWS_SES`. | `""` |
| `SMTP_SECURE` | `"false"` for STARTTLS on 587; `"true"` only for a 465 endpoint. | `""` (true only on 465) |
| `SMTP_AWS_SES` | `"true"` to send through SES instead of a relay. | `""` |
| `SMTP_FROM` | Relay only: From address. Keep it equal to `EMAIL_FROM_ADDRESS`. | `""` |
| `EMAIL_FROM_ADDRESS` | From address of every email. Required; the render fails when empty. With SES it must be a verified identity. | `""`; set via `_smtp_user` |
| `EMAIL_FROM_NAME` | Display name. Set via `_smtp_from_display`; replace it with a literal for a cluster-specific name. | `""` |

The mailbox login is `global.secrets.smtp.user` and `.password` (`SMTP_USER`, `SMTP_PASS`).

### Content and catalogue

| Key | What it is | Default |
|---|---|---|
| `content` | Shared text and links (T&C urls) that templates reference. Needs `version` and `entries`. NS reloads the file every 30 seconds, no restart. Empty renders nothing. | `{}` |
| `files/catalogue/ns-catalogue.json` | The templates and policies catalogue. `deploy_notification_service` copies it in from the saved app configs, which come from the schemas repo (`<network>/<brand>/ns-catalogue.json`, or `<network>/ns-catalogue.json` with no brand). Do not edit it in the chart. | none |

The catalogue is seeded once: NS adds missing templates and never rewrites existing ones. Change live copy through the NS admin API. Without the file the chart renders no catalogue, so a hand render is not a real deploy.

### Postgres and Redis

| Key | What it is | Default |
|---|---|---|
| `postgres.host`, `.port` | The shared Postgres. `global.cloud.postgres.host` (in `cloud-values.yaml`) wins when set. | `common-services-postgresql.common-services.svc.cluster.local`, `5432` |
| `postgres.database`, `.user` | Database and role from `common-services`. | `notification`, `notification` |
| `postgres.ssl` | `disable` or `require`. | `disable` |
| `redis.host`, `.port` | Shared Redis. Password is `global.secrets.redis.password`. | `common-services-redis-master.common-services.svc.cluster.local`, `6379` |

The database password is `global.secrets.postgres.notificationPassword`. NS creates its own tables on start.

### Keycloak auth and signing keys

NS accepts bearer tokens from Keycloak and signed requests (HMAC) from other services.

| Key | What it is | Default |
|---|---|---|
| `config.NS_AUTH_ALLOWED_AZP` | Keycloak clients allowed to call NS with a bearer token. Each also needs a `notification-service` role in the realm. | `signals-api` |
| `global.keycloakRealm`, `global.keycloak.host`, `global.publicHost` | The issuer is built from these. If no realm or host resolves, bearer auth is off and HMAC callers still work. | set in `global-values.yaml` |
| `global.keycloak.internalBaseUrl` | In-cluster Keycloak address used for the signing keys. | `http://keycloak-keycloak.common-services.svc.cluster.local:8080/auth` |

The HMAC keys are `global.secrets.notification.dpgApiClientSecret` (Signals), `.keycloakSecret` (Keycloak's OTP calls; must be the same value Keycloak uses) and `.adminSecret` (the `ns-admin` key for the admin API). NS skips an entry whose secret is empty.

`global.secrets.notification.recipientHashKey` keys the recipient hash on NS delivery records (`NS_RECIPIENT_HASH_KEY`, generated by `generate_secrets.sh`). NS does not start without it. Keep it for the life of the instance: a new key gives the same recipient a different hash, so earlier records no longer match a lookup.

### Secrets and sizing

| Key | Where | What it is |
|---|---|---|
| `global.secrets.msg91.authKey` | `secrets.yaml` | MSG91 key. |
| `global.secrets.pinnacle.apiKey`, `global.secrets.muzztech.apiKey` | `secrets.yaml` | Key for the chosen vendor. |
| `notification-service.secrets.existingSecret` | values | Use with `secrets.create: false` to supply your own Secret. |
| `notification-service.replicaCount`, `.autoscaling.*`, `.resources` | `global-resources.yaml` | Replicas and limits. |
| `notification-service.ingress.enabled` | values | Off by default; callers use the in-cluster service `notification-service` on port 3000. |

### Kubernetes feature fields

Fields that need a recent Kubernetes render only when the cluster is at the version shown. Set a value to its "off" form in `notification-service-overrides.yaml` to remove the field.

| Key | What it is | Default | Off |
|---|---|---|---|
| `notification-service.shutdown.preStopSleepSeconds` | preStop sleep on the container (1.34 and later), so it keeps serving while it leaves the Service. | `10` | `0` |
| `notification-service.shutdown.terminationGracePeriodSeconds` | Pod grace period, rendered only when the sleep is above `0`. Keep it above the sleep. | `40` | — |
| `notification-service.resizePolicy` | In-place resize policy (1.35 and later). Memory restarts the container, because the Node.js heap is set at start. | CPU `NotRequired`, memory `RestartContainer` | `[]` |
| `notification-service.podSecurityContext.seccompProfile` | Pod seccomp profile. | `{type: RuntimeDefault}` | `null` |

A map value is turned off with `null`, not `{}`: Helm merges `{}` into the default and keeps it.
