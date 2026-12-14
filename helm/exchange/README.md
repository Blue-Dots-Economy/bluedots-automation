# exchange

Umbrella chart for one **Blue Dots exchange**: the exchange adapter, its own Sunbird RC registry, the key generator, and the public front door with the handshake toolbox. Design: exchange-adapter `docs/plans/R1.7-Implementation-Plan.md`.

| Piece | What it is |
|---|---|
| `exchange-adapter` (subchart) | Signs outbound calls, verifies inbound ones against the registry, and runs the sync job that copies admitted exchanges' records into signals-search. **One replica only**: the sync job schedules in-process. |
| `exchange-registry` (subchart) | Sunbird RC v2.1.0, no auth, database `registry` in the shared Postgres. Cluster-only. |
| `exchange-keygen` (hook Job) | Creates the exchange's keyset in OpenBao when none exists; never overwrites. Runs before every install and upgrade; its log holds the public keys. |
| `exchange-frontdoor` | nginx serving the published documents and forwarding `/discover` to the adapter, plus a toolbox container for `handshake.py`. Public on the exchange host. |

It is installed by `install.sh deploy_exchange_layer`, after `deploy_signals`, together with its two dependencies: `helm/external-secrets` and `helm/openbao`. Nothing is deployed unless `_exchange_enabled` is `true` in `global-values.yaml`.

## Before the first install

1. **Choose the exchange id**: `_exchange_id` in `global-values.yaml`. It is the front door's public hostname, the key path in OpenBao, and this exchange's identity in every registry. Create its DNS record, pointing at the Kong proxy load balancer (`kubectl -n common-services get svc common-services-kong-proxy`). Changing it later means new keys and new admits with every peer.
2. **Secrets**: `bash install.sh apply_tf_random_passwords apply_tf_output_file` generates the registry password and the adapter's signals-search key (`exchange_adapter_api_key`).
3. **common-services** with `_exchange_enabled` on creates the `registry` role and database (`postgresBootstrap.registryRole`) and the `rl-exchange` rate-limit tier.
4. **signals**: the api migrate Job provisions the `exchange-adapter` service user (fixed id `usr_exchange_adapter`) once `EXCHANGE_ADAPTER_API_KEY` is set, and signals-search starts with `EXCHANGE_ENABLED`. It needs signals images that include migration `0021`.
5. **OpenBao, by hand, once per cluster**, from `opentofu/aws/<env>/`:
   ```bash
   bash install.sh deploy_external_secrets deploy_openbao
   ```
   This writes `~/openbao-<env>-unseal.key` and `~/openbao-<env>-init.json` (the root token). Keep both in the password manager.
6. **AppRole credentials, once**, with the root token:
   ```bash
   BAO_TOKEN=<root token> bash install.sh configure_exchange_vault
   ```
   This creates the Secrets `exchange-adapter-vault` and `exchange-keygen-vault` in the `exchange` namespace. Later runs, CI included, find them and need no token.
7. **Images**: `exchange-adapter` and `exchange-frontdoor.toolbox` tags in `global-images.yaml`. Both are published by exchange-adapter's tag-push CI.

Then `bash install.sh deploy_exchange_layer`.

## Operator commands

The handshake runs in the front door's toolbox container:

```bash
hs() { kubectl -n exchange exec deploy/exchange-frontdoor -c toolbox -- python3 handshake.py "$@"; }
hs register                          # this exchange's record in its own registry
hs publish --projection-ttl 86400    # write the documents the front door serves
hs verify <peer exchange id>
hs admit <peer exchange id>          # with each peer, both ways
hs list
hs suspend <peer> | hs remove <peer> # remove also purges the peer's copies from signals-search
```

Run a sync now (`/crawl/` is not public, so through a port-forward):

```bash
kubectl -n exchange port-forward deploy/exchange-adapter 8081:8081 &
curl -sS -X POST localhost:8081/crawl/sync -d '{"exchangeId":"<peer>"}'
```

## Rotation

- **AppRole secret ids:** run `BAO_TOKEN=<root token> scripts/openbao/openbao-exchange-approles.sh --exchange-id <id> --rotate`, then `kubectl -n exchange rollout restart deploy/exchange-adapter deploy/exchange-frontdoor`. The old secret ids are revoked once the new ones are stored.
- **The adapter's signals-search key:** regenerate it in OpenTofu, then run `apply_tf_output_file`, `deploy_signals` (which re-provisions the key) and `deploy_exchange`.
- **Signing keys:** keygen never overwrites a keyset. A new keyset means deleting it in OpenBao, re-registering, re-publishing and re-admitting with every peer. This is a planned change, not a routine one.

## Public surface

Only `https://<exchange id>/.well-known/*`, `/schemas/*`, `/mappings/*` and `/discover` (Kong, force-SSL with 308, HSTS, `rl-exchange` at 600/min). The adapter's `/exchange/v1/caller/` and `/crawl/`, the registry and OpenBao are cluster-only. Mapping files are values: `exchange-frontdoor.mappings.<peerId>.<file>`.

The exchange id may be a host another release already serves, such as a Signals host: only those four paths move to the front door. Then set `exchange-frontdoor.ingress.tls: false`, so Kong serves the certificate that host already has instead of a second one for the same name.

## Removing it

`helm uninstall exchange` keeps the front door's volume (`helm.sh/resource-policy: keep`). `install.sh destroy_exchange` deletes the namespace, which removes that volume and the AppRole Secrets. Re-creating them needs the root token. Keysets stay in OpenBao.
