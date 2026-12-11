# sunbird-rc

Umbrella chart for the parts of Sunbird RC that profile verification uses:

| Subchart | Purpose |
|---|---|
| `identity-service` | Creates each organisation's DID, signs verification records and serves each DID's `did.json`. |
| `vault` | Holds the private signing keys. A setup Job initialises and unseals it, and a sidecar unseals it again after every restart. |

Both subcharts are copied unchanged from the Sunbird RC team's charts (`Sunbird-RC/devops`, PR #11, commit `30caf01`, `deploy-as-code/helm/v2/credentialling/charts/`), under their MIT licence (`LICENSE`). Their database, nginx and other services are not used. Keep the copies unchanged so a later update is a plain diff; put our own additions in `templates/`.

Release and namespace are both `sunbird-rc`. Nothing is exposed outside the cluster.

## Turning it on

1. In `<env>/global-values.yaml`, set `_sunbird_rc_enabled: true` and `_sunbird_did_base_url: "https://<DID host>"`.
2. `bash install.sh apply_tf_random_passwords apply_tf_output_file`. This generates the identity database password into `global-secrets.yaml` and the database host into `global-cloud-values.yaml`.
3. `bash install.sh deploy_common_services`. Its bootstrap Job creates the `identity` role and database on the shared Postgres.
4. `bash install.sh deploy_sunbird_rc`.

`deploy_all_services` runs `deploy_sunbird_rc` after Keycloak. While `_sunbird_rc_enabled` is false, the release renders nothing.

## Things to know

- **The DID base URL is permanent.** It is part of every organisation's DID, so changing it once DIDs exist breaks every earlier verification. It must be `https://<host>[:port]` with no path, because the aggregator and Signals build and check DIDs as `did:web:<host>:<org id>`. The chart refuses any other form.
- **No `--wait`.** `deploy_sunbird_rc` installs without `--wait` and then waits for the rollouts. The identity service becomes Ready only after Vault's post-install setup Job has run, and with `--wait` Helm would wait for Ready before running that Job.
- **Who can reach it.** A NetworkPolicy lets only the `aggregator` and `signals` namespaces reach the identity service (`networkPolicy.allowedFromNamespaces`). The Vault chart's own policy lets only the identity service and the setup Job reach Vault. Both apply only on a cluster whose network plugin enforces NetworkPolicies.
- **The `vault-keys` Secret is the only copy of Vault's unseal keys and root token.** The identity service uses the root token, stored in the `vault-token` Secret. Back up `vault-keys` outside the cluster, together with the `data-vault-0` volume and the `identity` database. `destroy_sunbird_rc` uninstalls the release only. Never delete the namespace: that deletes `vault-keys`, and the Vault data can then never be unsealed.
- **Fixed names.** The Vault chart names its objects `vault`, `vault-setup`, `vault-keys` and `vault-token`, and its setup Job restarts `<release>-identity-service`. Keep one release per namespace.

## Not covered yet

- Serving `did.json` publicly at the DID host. Signals reads it from the identity service inside the cluster.
- Unsealing with a cloud KMS instead of keys kept in a Secret, and a supported Vault version (1.13.3 no longer gets security fixes).
- Backups and a tested restore for Vault and the `identity` database.
- Alerts on a sealed Vault or a failing identity service.
