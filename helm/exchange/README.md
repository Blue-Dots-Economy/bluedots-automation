# exchange

Umbrella chart for one **Blue Dots exchange**: the exchange adapter, its own Sunbird RC registry, the key generator, and the public front door with the handshake toolbox. Design: exchange-adapter `docs/plans/R1.7-Implementation-Plan.md`.

| Piece | What it is |
|---|---|
| `exchange-adapter` (subchart) | Signs outbound calls, verifies inbound ones against the registry, and runs the sync job that copies admitted exchanges' records into signals-search. **One replica only**: the sync job schedules in-process. |
| `exchange-registry` (subchart) | Sunbird RC v2.1.0, no auth, database `registry` in the shared Postgres. Cluster-only. |
| `exchange-keygen` (hook Job) | Creates the exchange's keyset in OpenBao when none exists; never overwrites. Runs before every install and upgrade; its log holds the public keys. |
| `exchange-frontdoor` | nginx serving the published documents and forwarding `/discover` to the adapter, plus a toolbox container for `handshake.py`. Public on the exchange host. |

It is installed by `deploy_services.sh deploy_exchange_layer`, after `deploy_search`, together with its two dependencies: `helm/external-secrets` and `helm/openbao`. Nothing is deployed unless `_exchange_enabled` is `true` in `global-values.yaml`.

## Before the first install

1. **Choose the exchange id**: `_exchange_id` in `global-values.yaml`. It is the front door's public hostname, the key path in OpenBao, and this exchange's identity in every registry. Create its DNS record, pointing at the Kong proxy load balancer (`kubectl -n common-services get svc common-services-kong-proxy`). Changing it later means new keys and new admits with every peer.
2. **Secrets**: `bash generate_secrets.sh` fills `global.secrets.postgres.registryPassword` and `global.secrets.apiKeys.exchangeAdapter` (the adapter's signals-search key) in `secrets.yaml`. An instance whose `secrets.yaml` predates them: add both as `""` (copy from `deploy/template/secrets.yaml`) first.
3. **common-services** with `_exchange_enabled` on creates the `registry` role and database (`postgresBootstrap.registryRole`) and the `rl-exchange` rate-limit tier.
4. **signals, then search**: the signals api migrate Job provisions the `exchange-adapter` service account (fixed id `e0000000-0000-7000-8000-000000000001`) once `EXCHANGE_ADAPTER_API_KEY` is set, and the search release starts with `EXCHANGE_ENABLED`. It needs signals images that include migration `0021`.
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

## Operator commands

The handshake runs in the front door's toolbox container:

```bash
hs() { kubectl -n exchange exec deploy/exchange-frontdoor -c toolbox -- python3 handshake.py "$@"; }
hs register                                     # this exchange's record in its own registry
hs publish --projection-ttl 86400               # write the documents the front door serves
hs verify  --network-id <peer exchange id>      # fetch and check a peer's documents
hs admit   --network-id <peer> --direction source     # we sync their records
hs admit   --network-id <peer> --direction requester  # they may sync ours
hs list
hs suspend --network-id <peer> --direction <source|requester>
hs remove  --network-id <peer>                  # also purges the peer's copies from signals-search
```

Run a sync now (`/crawl/` is not public, so through a port-forward):

```bash
kubectl -n exchange port-forward deploy/exchange-adapter 8081:8081 &
curl -sS -X POST localhost:8081/crawl/sync -d '{"exchangeId":"<peer>"}'
```

## Rotation

- **AppRole secret ids:** run `BAO_TOKEN="$(scripts/openbao/openbao-login.sh --env <instance> --role exchange-admin)" scripts/openbao/openbao-exchange-approles.sh --exchange-id <id> --rotate`, then `kubectl -n exchange rollout restart deploy/exchange-adapter deploy/exchange-frontdoor`. The old secret ids are revoked once the new ones are stored.
- **The adapter's signals-search key:** set `global.secrets.apiKeys.exchangeAdapter` to `""` in `secrets.yaml`, run `bash generate_secrets.sh`, then `deploy_signals` (which re-provisions the key) and `deploy_exchange`, which restarts the adapter and front door on the new key (`checksum/secret`). With `global.existingSecret`, the chart cannot see the Secret's contents: after changing it, `kubectl -n exchange rollout restart deploy/exchange-adapter deploy/exchange-frontdoor`.
- **Signing keys:** keygen never overwrites a keyset. A new keyset means deleting it in OpenBao, re-registering, re-publishing and re-admitting with every peer. This is a planned change, not a routine one.

## Public surface

Only `https://<exchange id>/.well-known/*`, `/schemas/*`, `/mappings/*` and `/discover` (Kong, force-SSL with 308, HSTS, `rl-exchange` at 600/min). The adapter's `/exchange/v1/caller/` and `/crawl/`, the registry and OpenBao are cluster-only. Inside the cluster, NetworkPolicies (`networkPolicy.enabled`, on by default) let only the adapter and the front door reach the registry, and only the front door reach the adapter; they take effect where the CNI enforces NetworkPolicies (on EKS, the VPC CNI with network policy enabled). Mapping files are values: `exchange-frontdoor.mappings.<peerId>.<file>`, set in the instance's `exchange-overrides.yaml`.

The exchange id may be a host another release already serves, such as a Signals host: only those four paths move to the front door. Then set `exchange-frontdoor.ingress.tls: false` in `exchange-overrides.yaml`, so Kong serves the certificate that host already has instead of a second one for the same name.

## Removing it

`helm uninstall exchange` keeps the front door's volume (`helm.sh/resource-policy: keep`). `deploy_services.sh destroy_exchange` deletes the namespace, which removes that volume and the AppRole Secrets. Re-creating them needs the root token. Keysets stay in OpenBao.
