# exchange

Umbrella chart for one **Blue Dots exchange**: the exchange adapter, its own Sunbird RC registry, the key generator, and the public front door. Design: exchange-adapter `docs/plans/R1.7-Implementation-Plan.md`; Release 2 shape: `docs/plans/R2.6-Implementation-Plan.md`.

| Piece | What it is |
|---|---|
| `exchange-adapter` (subchart: config, Service) | Signs outbound calls, verifies inbound ones against the registry, runs the sync job, the action entry, the Operator APIs the aggregator console calls, and the handshake. It runs in the exchange pod below (`exchange-adapter.deployment.enabled: false`). **One replica only**: the sync job schedules in-process. |
| `exchange-registry` (subchart) | Sunbird RC v2.1.0, no auth, database `registry` in the shared Postgres. Cluster-only. |
| `exchange-keygen` (hook Job) | Creates the exchange's keyset in OpenBao when none exists; never overwrites. Runs before every install and upgrade; its log holds the public keys. |
| exchange pod (`exchange-frontdoor` Deployment) | The adapter, nginx (the front door: the published documents and the message paths, forwarded to the adapter on localhost) and a toolbox container for `handshake.py`, sharing one ReadWriteOnce volume: the adapter writes what the front door serves. Its init container `exchange-init` registers this exchange and publishes it on the first start. Public on the exchange host. |

It is installed by `deploy_services.sh deploy_exchange_layer`, after `deploy_search`, together with its two dependencies: `helm/external-secrets` and `helm/openbao`. Nothing is deployed unless `_exchange_enabled` is `true` in `global-values.yaml`.

## Before the first install

1. **Choose the exchange id**: `_exchange_id` in `global-values.yaml`. It is the front door's public hostname, the key path in OpenBao, and this exchange's identity in every registry. Create its DNS record, pointing at the Kong proxy load balancer (`kubectl -n common-services get svc common-services-kong-proxy`). Changing it later means new keys and new admits with every peer.
2. **Secrets**: `bash generate_secrets.sh` fills `global.secrets.postgres.registryPassword` and `global.secrets.keycloak.exchangeAdapterClientSecret` (the secret of the Keycloak client `exchange-adapter`, the adapter's token for signals and search) in `secrets.yaml`. An instance whose `secrets.yaml` predates them: add both as `""` (copy from `deploy/template/secrets.yaml`) first.
3. **common-services** with `_exchange_enabled` on creates the `registry` role and database (`postgresBootstrap.registryRole`) and the `rl-exchange` rate-limit tier.
4. **keycloak, signals, then search**: the keycloak release carries the client `exchange-adapter` (the realm file for a new realm; its init Job creates it in an existing one). The signals api migrate Job provisions the `exchange-adapter` service org and member (no API key), `KEYCLOAK_SERVICE_CLIENT_IDS` lets its token in, and `EXCHANGE_ACTIONS_ENABLED` follows the exchange switch. The search release starts with `EXCHANGE_ENABLED` and derives `KEYCLOAK_ISSUER_URL` and `KEYCLOAK_JWKS_URL` from `global.keycloak`. The aggregator api gets `EXCHANGE_ADAPTER_URL` (`global.exchange.adapterUrl`) for the console's Exchange pages.
5. **OpenBao, by hand, once per cluster**, from `deploy/` with `INSTANCE_DIR` exported:
   ```bash
   bash deploy_services.sh deploy_external_secrets deploy_openbao
   ```
   This writes `~/openbao-<instance>-unseal.key` and `~/openbao-<instance>-init.json` (the root token), `<instance>` being the instance folder name. Keep both in the password manager.
6. **AppRole credentials, once**:
   ```bash
   bash deploy_services.sh configure_exchange_vault
   ```
   It logs in as `exchange-admin` (a 10-minute token that may only manage the exchange's AppRoles; created by `openbao-configure.sh --exchange-id`, which also writes the three exchange policies, so exchange-admin cannot write a policy itself), so the root token is not needed. A store configured before that role existed first runs `BAO_TOKEN=<root token> scripts/openbao/openbao-configure.sh --env <instance> --eso-namespace exchange --exchange-id <id>` once; once the credentials exist, revoke the root token (`bao token revoke -self` with it) and regenerate one from the recovery keys (`bao operator generate-root`) only for break-glass.
   This creates the Secrets `exchange-adapter-vault`, `exchange-keygen-vault` and `exchange-toolbox-vault` in the `exchange` namespace, each limited to this exchange's keyset: the adapter and the toolbox may read it, keygen may only create it. To limit where they may log in from, run `scripts/openbao/openbao-exchange-approles.sh --bound-cidrs <pod CIDRs>` instead. Later runs, CI included, find them and need no token.
7. **Images**: `exchange-adapter` and `exchange-frontdoor.toolbox` tags in `global-images.yaml`. Both are published by exchange-adapter's tag-push CI. Set `imagePullSecret.private: true` on any that is private.
8. **Overrides**: copy `external-secrets-overrides.yaml`, `openbao-overrides.yaml` and `exchange-overrides.yaml` from `deploy/template/` into the instance folder (`deploy_services.sh` stops without them).

Then `bash deploy_services.sh deploy_exchange_layer`.

## First start and operation

On the first start, `exchange-init` registers this exchange and publishes its signed documents; a restart changes nothing, and documents carrying another key (the keyset was replaced) are published again. A new exchange trusts no other: nothing is shared until a handshake is approved. Connecting, approving, suspending and publishing again are done by the network admin on the aggregator console's **Exchange** pages.

`handshake.py` stays in the toolbox container, for recovery:

```bash
hs() { kubectl -n exchange exec deploy/exchange-frontdoor -c toolbox -- python3 handshake.py "$@"; }
hs verify  --network-id <peer exchange id>      # fetch and check a peer's documents
hs admit   --network-id <peer> --direction source     # we sync their records
hs admit   --network-id <peer> --direction requester  # they may sync ours
hs list
hs suspend --network-id <peer> --direction <source|requester>
hs remove  --network-id <peer>                  # also purges the peer's copies from signals-search
```

Run a sync now (`/crawl/` is not public, so through a port-forward):

```bash
kubectl -n exchange port-forward deploy/exchange-frontdoor 8081:8081 &
curl -sS -X POST localhost:8081/crawl/sync -d '{"exchangeId":"<peer>"}'
```

## Rotation

- **AppRole secret ids:** run `BAO_TOKEN="$(scripts/openbao/openbao-login.sh --env <instance> --role exchange-admin)" scripts/openbao/openbao-exchange-approles.sh --exchange-id <id> --rotate`, then `kubectl -n exchange rollout restart deploy/exchange-frontdoor`. The old secret ids are revoked once the new ones are stored.
- **The adapter's client secret:** set `global.secrets.keycloak.exchangeAdapterClientSecret` to `""` in `secrets.yaml`, run `bash generate_secrets.sh`, then `deploy_keycloak` (its init Job sets the new secret on the client) and `deploy_exchange`. The pod does not see a changed Secret by itself: `kubectl -n exchange rollout restart deploy/exchange-frontdoor`.
- **Signing keys:** keygen never overwrites a keyset. A new keyset means deleting it in OpenBao, re-registering, re-publishing and re-admitting with every peer. This is a planned change, not a routine one.

## Public surface

On the exchange host: `/.well-known/*`, `/schemas/*`, `/mappings/*`, and the signed message paths `/discover`, `/confirm`, `/on_status`, `/update`, `/cancel` and `/exchange/v1/handshake/{request,accepted,withdrawn}` (Kong, force-SSL with 308, HSTS, `rl-exchange` at 600/min). On the signals API hosts, `templates/actions-ingress.yaml` sends `/api/v1/action/perform`, `/perform/bulk` and `/update-status` to the adapter (`exchange-actions.ingress`). The adapter's `/exchange/v1/caller/`, `/crawl/` and Operator APIs, the registry and OpenBao are cluster-only. Inside the cluster, NetworkPolicies (`networkPolicy.enabled`, on by default) let only this exchange's pods reach the registry, and only the ingress controller (`networkPolicy.ingressControllerNamespaces`) and the Operator API callers (`networkPolicy.operatorNamespaces`) reach the exchange pod; they take effect where the CNI enforces NetworkPolicies (on EKS, the VPC CNI with network policy enabled). Mapping files are values: `exchange-frontdoor.mappings.<peerId>.<file>`, set in the instance's `exchange-overrides.yaml`.

The exchange id may be a host another release already serves, such as a Signals host: only those paths move to the front door. Then set `exchange-frontdoor.ingress.tls: false` in `exchange-overrides.yaml`, so Kong serves the certificate that host already has instead of a second one for the same name.

## Removing it

`helm uninstall exchange` keeps the front door's volume (`helm.sh/resource-policy: keep`). `deploy_services.sh destroy_exchange` deletes the namespace, which removes that volume and the AppRole Secrets. Re-creating them needs the root token. Keysets stay in OpenBao.
