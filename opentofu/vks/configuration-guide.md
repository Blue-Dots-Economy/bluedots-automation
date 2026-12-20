# Configuration guide: what to update where

Everything an environment needs filled in before a deploy, file by file. `<env>` is the environment folder created by `./new-env.sh <name>` (for example `alimco-dev-cluster/`). Edit the copies in `<env>/` and `istio/`, never the files in `template/`.

Any value still set to `UPDATE_THIS_VALUE` is a placeholder that must be replaced, unless this guide says it can stay.

## Values to collect first

| Value | Where it comes from | Used in |
|---|---|---|
| Public hostnames (signals, seeker, provider, aggregator, auth, storage) | DNS owner | `global-values.yaml`, `global-cloud-values.yaml`, `istio/` |
| Harbor host, project, user and password | TCL | `env.sh`, `GHCR_PAT` at deploy time |
| Postgres host and admin user | TCL | `global-cloud-values.yaml`, `global-secrets.yaml` |
| Istio gateway namespace and pod label | TCL, or `kubectl get svc -A \| grep -i istio` then the Service's selector | `istio/` |
| Istio gateway internal LB IP | `kubectl -n <istio-ns> get svc` (EXTERNAL-IP) | `global-values.yaml` (`hostAliases`), `istio/05` |
| Pod CIDR | `kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}'` | `global-values.yaml` (`trusted_ips`) |
| Default StorageClass name | `kubectl get sc` | `STORAGE_CLASS_TYPE` at deploy time |
| SMTP, SMS (Pinnacle or MSG91), Google Maps, Raya credentials | Vendor consoles | `secrets.yaml`, `global-values.yaml` |
| Let's Encrypt contact email | A monitored team mailbox | `istio/01-clusterissuer.yaml` |

## 1. `<env>/env.sh`

Loaded by `install.sh` on every run.

| Variable | Set to |
|---|---|
| `IMAGE_REGISTRY` | `<harbor-host>/<harbor-project>`, used for every image in `global-images.yaml` |
| `GHCR_SERVER` | `<harbor-host>` only, no scheme or path |
| `GHCR_USER` | Harbor user, in single quotes |
| `NAMESPACE_LABELS` (optional) | `key=value` labels the platform requires on namespaces, for example `app=customer` |

Do not put the Harbor password here. Export it as `GHCR_PAT` only when running `create_namespaces_and_secrets`.

## 2. `<env>/global-images.yaml`

Registry prefixes come from `IMAGE_REGISTRY`, so only the `tag:` values change. Set each one to the tag you mirrored to Harbor (see `jumpnode-scripts/mirror-list.*.txt`).

## 3. `<env>/global-values.yaml`

Edit the anchors at the top; the rest of the file reads them.

| Key | Set to |
|---|---|
| `_signals_public_hosts` | All signals hostnames (main, seeker, provider) |
| `_signals_host_bindings` | `<host>=<network>/<domain>` pairs separated by `;`, or `""` for a single host |
| `_signals_ui_urls` | `provider=https://<provider-host>/auth/login,seeker=https://<seeker-host>/auth/login`, or `""` |
| `_campaign_manager_redirect_uris` | Campaign Manager callback URL(s); must not be empty |
| `_aggregator_host` | Aggregator hostname |
| `_auth_host` | Keycloak hostname, or `""` to serve it at `<aggregator_host>/auth`. Changing it later logs everyone out |
| `_signals_served_domains`, `_network`, `_brand` | Network and brand names for this instance |
| `_keycloak_realm` | Realm name; do not change it on a live instance |
| `_s3_export_instance_id` | Instance id for the export path |
| `_college_dataset`, `_geo_country` | UI dataset (`ka`, `up` or `""`) and country code |
| `_smtp_host`, `_smtp_port`, `_smtp_user`, `_smtp_from`, `_smtp_from_display` | Mail server settings and the From address and name |
| `_aggregator_admin_emails`, `support_email`, `_consent_support_email` | Real mailboxes |
| Rate-limit anchors | Leave the defaults unless told otherwise |

Further down the file:

| Key | Set to |
|---|---|
| `global.hostAliases[0].ip` and `hostnames` | Istio gateway internal LB IP and every public hostname. Needed only while hairpin NAT is missing; remove the block once it works |
| `global.signalstack.actingOrgId` | Leave the placeholder; set it after signals is deployed (step 9) |
| `minio.buckets[].name`, the bucket ARNs in the policy, and the `customCommands` bucket | The MinIO bucket name, the same everywhere (template: `alimco-dev`) |
| `minio.users[0].accessKey` | The value `generate_passwords` puts in `s3-export.s3.credentials.accessKeyId` in `global-secrets.yaml` |
| `kong.env.trusted_ips` | The pod CIDR(s), comma-separated |
| `notification-service.config.SMS_PROVIDER` | `pinnacle` or `msg91` |
| `notification-service.config.PINNACLE_TEMPLATE_*` (4 keys) | One JSON row per app with the DLT template id, text and `urlHosts`; only for Pinnacle |

## 4. `<env>/global-cloud-values.yaml`

Values the platform hands over. `<host>` is the first entry of `_signals_public_hosts`.

| Key | Set to |
|---|---|
| `global.s3.bucket`, `s3-export.s3.bucket` | The MinIO bucket name (same as in `global-values.yaml`) |
| `global.s3.publicEndpoint` | `https://<storage-host>` |
| `global.dataPlatform.postgresHost`, `postgres.host`, `api.postgres.host`, `search.postgres.host` | The Postgres host, the same value in all four |
| `postgresBootstrap.enabled` | `true` for the first deploy, so the roles and databases are created |
| `api.config.API_DOMAIN`, `FRONTEND_BASE_URL`, `ALLOWED_ORIGINS` | `https://<host>` |
| `api.config.UI_HOST_BINDINGS`, `ui.hostBindings` | Same pairs as `_signals_host_bindings`, or `""` |
| `api.config.NETWORK_CONFIG_LOCAL_FILE` | `/app/schemas/<network>.json` |
| `api.schemas.apiInternalUrl`, `crossNetworkUrl` | `https://<host>` |

## 5. `<env>/secrets.yaml`

Third-party credentials. `generate_passwords` copies them into `global-secrets.yaml` on every run. Leave a key as `UPDATE_THIS_VALUE` if the instance doesn't use that service.

| Key | Set to |
|---|---|
| `smtp_user`, `smtp_password` | Mail server login |
| `msg91_auth_key`, `msg91_template_id` | MSG91 only |
| `pinnacle_api_key`, `pinnacle_sender_id`, `pinnacle_dlt_entity_id`, `pinnacle_login_otp_template_id`, `sms_login_otp_body` | Pinnacle only; the body must match the DLT-approved text exactly |
| `google_maps_api_key` | Browser key for the signals hosts |
| `google_geocoding_api_key` | Server key |
| `aggregator_google_maps_api_key` | Browser key for the aggregator host |
| `raya_api_key` | Only if the voice channel is used |

## 6. `<env>/global-secrets.yaml`

Run `bash install.sh generate_passwords` first. It fills every random password and copies in `secrets.yaml`. Then fill these by hand:

| Key | Set to |
|---|---|
| `credentials.postgresAdminUser` | The Postgres admin login from TCL |
| `credentials.postgresAdminPassword` | Its password, replacing the generated one |
| `s3-export.databaseUrl` | `postgresql://signals_export_ro:<signalsExportRoPassword>@<postgres-host>:5432/dpg` |
| `s3-export.aggDatabaseUrl` | `postgresql://aggregator_export_ro:<aggregatorExportRoPassword>@<postgres-host>:5432/aggregator` |

Take the two passwords from the `credentials` block in the same file. Re-running `generate_passwords` never overwrites a filled value.

## 7. `istio/`

One shared copy for the checkout, not per environment. All hostname lists must match each other.

| File | Update |
|---|---|
| `01-clusterissuer.yaml` | `email`: Let's Encrypt contact mailbox |
| `02-certificate.yaml` | `namespace` (Istio gateway namespace) and `dnsNames`: every public hostname except storage |
| `03-gateway.yaml` | `namespace`, the `selector` label (`istio-ingressgateway: <label>`), and `hosts` in each server block (storage host in its own block) |
| `04-virtualservice.yaml` | `namespace` and `hosts`: the same list as `03` |
| `05-certmanager-hostaliases-INTERIM.yaml` | The gateway internal LB IP and hostnames; apply only while hairpin NAT is missing |
| `06-storage-certificate.yaml` | `namespace` and the storage hostname in `dnsNames`; skip if there is no storage host |
| `07-minio-s3-ingress.yaml` | `host`: the storage hostname, same as `06` |

## 8. At deploy time (shell, not files)

| Variable | When |
|---|---|
| `GHCR_PAT='<harbor-password>'` | Before `bash install.sh create_namespaces_and_secrets` |
| `STORAGE_CLASS_TYPE=<storage-class>` | Before `bash install.sh apply_default_sc` |

## 9. After signals is deployed

1. Get the signals org id. `get-signalstack-org-id.sh` expects an in-cluster Postgres; with an external host, query it with `psql` from the jump node instead.
2. Put it in `global.signalstack.actingOrgId` in `global-values.yaml`.
3. Run `bash install.sh deploy_aggregator`.

## Check before deploying

```bash
grep -rn UPDATE_THIS_VALUE <env>/ istio/
```

Anything left should be a service this instance doesn't use.
