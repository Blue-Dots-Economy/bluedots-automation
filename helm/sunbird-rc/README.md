# sunbird-rc

Umbrella chart for the parts of Sunbird RC that profile verification uses:

| Subchart | Purpose |
|---|---|
| `identity-service` | Creates each organisation's DID, signs verification records and serves each DID's `did.json`. |
| `vault` | Holds the private signing keys. A setup Job initialises and unseals it, and a sidecar unseals it again after every restart. |

Both subcharts are copied from the Sunbird RC team's charts (`Sunbird-RC/devops`, PR #11, commit `30caf01`, `deploy-as-code/helm/v2/credentialling/charts/`), under their MIT licence (`LICENSE`). Four changes only: their comment lines are removed, the identity chart renders its own database Secret only when `global.db.password` is set, it builds `WEB_DID_BASE_URL` as `https://<global.sunbirdRc.didHost>`, and its Ingress is removed because the service runs with auth off. Their database, nginx and other services are not used. Change nothing else in the copies, so a later update stays a small diff; put our own additions in `templates/`.

Release and namespace are both `sunbird-rc`. Nothing is exposed outside the cluster.

## The identity database

The release creates its own database, the way `helm/campaign-manager` does, so no new generated secret is needed:

- Before every install and upgrade, a Secret `<release>-identity-service` holds the identity password and `DATABASE_URL`. The password is generated on first install and read back from that Secret on later runs.
- A Job (`<release>-identity-service-dbinit`) then logs in as the Postgres admin (`global.secrets.postgres.adminPassword`, already in `secrets.yaml`), creates the `identity` role and database if missing, and sets the role's password to the one in the Secret. It is safe to re-run.
- The host is `global.db.host`, or else `global.database.host`, which `cloud-values.yaml` already sets for every instance.
- Both are Helm hooks, so `helm uninstall` leaves the Secret behind and a re-install reuses the same password.

Setting `global.db.password` turns this off: the identity chart then builds `DATABASE_URL` itself, and the role and database must already exist.

The database Job has two settings, both on Kubernetes 1.34 or later only:

| Key | What it does | Default | Off |
|---|---|---|---|
| `jobs.podReplacementPolicy` | A retry starts only after the failed pod has fully stopped. | `Failed` | `""` |
| `jobs.podFailurePolicy.enabled` | A pod evicted during a node update does not use up a retry, and an SQL error (psql exit code 3) fails the Job at once instead of retrying. "Database not reachable" still retries. Needs `jobs.podReplacementPolicy: Failed`. | `true` | `false` |

## Turning it on

1. In the instance's `sunbird-rc-overrides.yaml`, set `vault.enabled` and `identity-service.enabled` to `true`.
2. In the instance's `global-values.yaml`, set the DID host anchor that feeds `global.sunbirdRc.didHost`. The aggregator and Signals read the same anchor, so the host cannot differ between them.
3. `bash deploy_services.sh deploy_sunbird_rc`. One run creates the database, starts Vault, initialises and unseals it, and starts the identity service.

`deploy_all_services` runs `deploy_sunbird_rc` last. While it is switched off, the release renders nothing.

## Things to know

- **The DID host is permanent.** It is part of every organisation's DID, so changing it once DIDs exist breaks every earlier verification. It must be `<host>[:port]` with no scheme or path, because the aggregator and Signals build and check DIDs as `did:web:<host>:<org id>`. The chart refuses any other form.
- **No `--wait`.** `deploy_sunbird_rc` installs without `--wait` and then waits for the rollouts. The identity service becomes Ready only after Vault's post-install setup Job has run, and with `--wait` Helm would wait for Ready before running that Job.
- **Who can reach it.** A NetworkPolicy lets only the `aggregator` and `signals` namespaces reach the identity service (`networkPolicy.allowedFromNamespaces`). The Vault chart's own policy lets only the identity service and the setup Job reach Vault. Both apply only on a cluster whose network plugin enforces NetworkPolicies.
- **The `vault-keys` Secret is the only copy of Vault's unseal keys and root token.** The identity service uses the root token, stored in the `vault-token` Secret. Back up `vault-keys` outside the cluster, together with the `data-vault-0` volume and the `identity` database. `destroy_sunbird_rc` uninstalls the release only. Never delete the namespace: that deletes `vault-keys`, and the Vault data can then never be unsealed.
- **Fixed names.** The Vault chart names its objects `vault`, `vault-setup`, `vault-keys` and `vault-token`, and its setup Job restarts `<release>-identity-service`. Keep one release per namespace.

## Not covered yet

- Serving `did.json` publicly at the DID host. Signals reads it from the identity service inside the cluster.
- Unsealing with a cloud KMS instead of keys kept in a Secret, and a supported Vault version (1.13.3 no longer gets security fixes).
- Backups and a tested restore for Vault and the `identity` database.
- Alerts on a sealed Vault or a failing identity service.
