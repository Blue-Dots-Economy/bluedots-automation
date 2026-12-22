# opentofu/vks — deploying Blue Dots Economy onto TCL's VKS

No terraform here — TCL/ALIMCO provisions the cluster, so this is Helm-only.
`install.sh` is the single entrypoint for config and deploy. Run every
command below from `opentofu/vks/` itself — there's no need to `cd` into the
environment directory.

## Layout

| Path | What it is |
|---|---|
| `template/` | Committed defaults — never edit a deployment's real config here |
| `<name>/` | One environment's real config (e.g. `alimco-dev-cluster/`) — gitignored, created by `new-env.sh` |
| `install.sh` | Shared dispatcher — `bash install.sh <function>` |
| `new-env.sh` | Creates/switches the active environment |
| `istio/` | TCL's shared ingress manifests — one shared copy, hand-edited in place (see below) |

## 1. Create (or switch to) an environment

```bash
cd opentofu/vks
./new-env.sh alimco-dev-cluster      # default name if omitted: dev-cluster
```

This copies `template/` into `opentofu/vks/alimco-dev-cluster/` (stripping
`.example` off every filename) and marks it **active** in `.active-env`
(gitignored, local to this checkout). `install.sh` always reads the active
environment — no `cd`, no exporting anything. Running `new-env.sh` again on a
name that already exists just switches to it; it never overwrites a
filled-in environment.

The name must end in `-cluster` — that's the `.gitignore` rule that keeps a
filled-in environment's real secrets and domains out of git.

## 2. Fill in the config, before anything else

Every key to update, file by file (including `istio/`): [configuration-guide.md](configuration-guide.md).

| File | Edit it for |
|---|---|
| `alimco-dev-cluster/global-images.yaml` | Image tags you mirrored to Harbor |
| `alimco-dev-cluster/global-values.yaml` | Hosts, brand/network, SMTP host, app config (anchors at the top) |
| `alimco-dev-cluster/global-cloud-values.yaml` | Host/bucket/endpoint values TCL/ALIMCO hands you (no secrets) |
| `alimco-dev-cluster/secrets.yaml` | Hand-entered third-party secrets (SMTP password, MSG91, Google Maps, …) |

```bash
bash install.sh generate_passwords      # fills every random secret into global-secrets.yaml
```

Safe to re-run anytime: it only fills an empty value, and it re-syncs
`secrets.yaml` into `global-secrets.yaml` on every run.

## 3. Wire up TCL's shared ingress (once per environment)

TCL doesn't give Kong its own public IP — the only public entry point is
TCL's shared Istio/Envoy ingress. `istio/` is **one shared location**, not
copied per environment: edit every file in it with this environment's real
hostnames, namespace, and Envoy workload label (ask TCL) before deploying.

```bash
export STORAGE_CLASS_TYPE=<name>        # from: kubectl get sc
bash install.sh apply_default_sc
bash install.sh create_namespaces_and_secrets
bash install.sh deploy_common_services
bash install.sh apply_istio_gateway        # after common-services, before the certificate
bash install.sh apply_istio_certificate    # after apply_istio_gateway, or the ACME challenge hangs pending
```

## 4. Deploy the app charts, in this order

```bash
bash install.sh deploy_keycloak
bash install.sh deploy_notification_service
bash install.sh deploy_signals
bash get-signalstack-org-id.sh      # copy the id into global.signalstack.actingOrgId in global-values.yaml
bash install.sh deploy_search
bash install.sh deploy_aggregator
```

`deploy_all_services` chains everything (including `monitoring`) — skip it
if this environment doesn't use the monitoring chart and run the individual
`deploy_*` functions above instead. `deploy_campaign_manager` and
`deploy_s3_exporter` are standalone (not part of either path); see
`configuration-guide.md` for their own per-chart values files.

## Per-release overrides

`template/` ships a `<release>-overrides.yaml` for every release except
`monitoring` and `campaign-manager`: `common-services`, `keycloak`,
`notification-service`, `signals`, `search`, `aggregator`, `s3-export`.
`install.sh` passes a release's override file right after `global-values.yaml`
if it exists in the active environment, so it's optional — an environment
that predates this split still deploys correctly with everything in one
`global-values.yaml`. Put ingress settings, feature switches, in-cluster
service hosts and subchart on/off toggles there; keep `global-values.yaml`
itself to what's shared across releases or driven by the anchors at its top.

## Private images

`IMAGES_PUBLIC` defaults to `false` (private registry, e.g. Harbor; the secret name is `ghcr-pull`
either way). Set the registry in `<env>/env.sh`, which `install.sh` loads on every run, so a new
shell needs no exports:

```bash
export GHCR_SERVER='<registry-host>'   # host only, no scheme or path
export GHCR_USER='<registry-user>'
```

`env.sh` also sets `IMAGE_REGISTRY` (`<harbor-host>/<project>`), which `install.sh` substitutes for
`${IMAGE_REGISTRY}` in `global-images.yaml`. Point a new instance at its own registry by changing that one value.

Only `create_namespaces_and_secrets` needs the token, so export it for that one step and keep it
out of `env.sh`:

```bash
export GHCR_PAT=<registry-token>
```

## Reference

- `bash install.sh` with no arguments prints the full command list.
- `bash install.sh preflight` checks tooling, cluster reachability, and that
  the active environment's config files exist.
- Full secret/config key reference: Creds Management doc (linked from the
  ALIMCO Dev Deployment guide).
