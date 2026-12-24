# Prerequisite checks

Three scripts that check the requirements in [`../vks-prerequsites.md`](../vks-prerequsites.md) before a deploy. Run them from the jump node, in this order. Each prints `PASS`, `FAIL` or `WARN` per check, a summary line at the end, and exits non-zero if anything failed. Every check gives up after 15 seconds.

| Script | Checks | Changes anything? | When to run |
|---|---|---|---|
| `check-jumpnode.sh` | The jump node itself: tools and outbound internet | No | First, after cloning the repo |
| `check-cluster-access.sh` | The kubeconfig: cluster access and permissions | No (read-only) | Once the kubeconfig is on the jump node |
| `check-cluster-pull-egress.sh` | The cluster in action: create a namespace, pull from Harbor, outbound access from a pod | Yes, a temporary namespace that it deletes at the end | After the images are mirrored to Harbor |

The scripts read the environment folder from `../.active-env` (written by `new-env.sh`). Set `ENV_DIR=<path>` to use a different one.

## check-jumpnode.sh

```bash
bash check-jumpnode.sh
```

- **Tools:** `kubectl`, `helm`, `docker`, `git`, `psql` and `curl` must be installed and runnable by this user. `python3` and `jq` are optional (`WARN`).
- **Outbound internet:** HTTPS to `github.com`, `raw.githubusercontent.com`, `api.github.com`, `ghcr.io` and `docker.io`.
- **Harbor:** the host part of `IMAGE_REGISTRY` in `env.sh`. Set `HARBOR_HOST` to check a different host; without either it prints `WARN`.

## check-cluster-access.sh

```bash
bash check-cluster-access.sh <kubeconfig>
```

Without an argument it uses `$KUBECONFIG`, then the first `~/*.conf`.

- **Access:** the cluster is reachable, and this kubeconfig can create namespaces and CRDs and is cluster-admin.
- **Platform:** all nodes are `Ready` and Istio is installed.
- **Info:** prints the pod CIDRs, needed for Kong `trusted_ips`.

## check-cluster-pull-egress.sh

```bash
export GHCR_PAT='<harbor-password>'
PG_HOST=<postgres-host> SMS_URL=https://<sms-api-host>/ PUBLIC_HOST=<public-hostname> \
  bash check-cluster-pull-egress.sh <kubeconfig>
```

Needs `IMAGE_REGISTRY`, `GHCR_SERVER` and `GHCR_USER` in `env.sh`, and the test image `curlimages/curl:8.24.0` mirrored to Harbor (it is in `jumpnode-scripts/mirror-list.thirdparty.txt`).

It stops at the first failing setup step:

1. Creates the namespace `bluedots-prereq-check`, labelled with `NAMESPACE_LABELS` if set.
2. Creates a pull secret from the Harbor user and password.
3. Starts a pod from `<IMAGE_REGISTRY>/curlimages/curl:8.24.0` and waits up to 120 seconds for it to run. On failure it prints the reason and the pod events, for example `401 Unauthorized` (wrong user or password) or `not found` (image not mirrored).
4. From inside the pod it checks:
   - DNS
   - `raw.githubusercontent.com`, `maps.googleapis.com` and `acme-v02.api.letsencrypt.org`
   - the SMTP host and port from `global-values.yaml`
   - `SMS_URL`, `PG_HOST` (port 5432) and `PUBLIC_HOST` (hairpin NAT), only when set; otherwise `WARN`
5. Deletes the namespace, even when a check failed.

Options:

| Variable / flag | Default | Use |
|---|---|---|
| `--keep` | off | Keep the namespace and pod for debugging; delete it afterwards with `kubectl delete ns bluedots-prereq-check` |
| `PULL_TIMEOUT` | `120` | Seconds to wait for the image pull |
| `TEST_IMAGE` | `<IMAGE_REGISTRY>/curlimages/curl:8.24.0` | A different test image (needs `curl`, `nc` and `nslookup`) |
| `SMTP_HOST`, `SMTP_PORT` | from `global-values.yaml` | Check a different mail server |
| `PG_PORT` | `5432` | Postgres port |
