# VKS prerequisites

What must be in place before running `install.sh` on a VKS environment. Everything below is provided by the client or TCL. We do not create any of it. Never commit real values; share credentials over an approved channel only.

## 1. Prerequisites

### Credentials and access to collect

| Item | What we need | Provided by |
|---|---|---|
| VPN | Gateway host and port, VPN username and password | TCL |
| Jump node | Host or IP, SSH user, and password or key | TCL |
| VKS cluster | Kubeconfig file(s) for the application cluster, with temporary cluster-admin | TCL |
| DB cluster | Kubeconfig file(s) for the cluster where Postgres is deployed (read access is enough to check it) | TCL |
| Postgres | Host, port, admin username and admin password | TCL |
| Harbor | Registry host, project name, Harbor user and password (push and pull) | TCL |
| GitHub | A PAT with `read:packages`, SSO-authorized, for private images | Us / client |

### Rules

- **The jump node must reach both clusters through kubeconfig.** Check each file with `kubectl --kubeconfig <file> get nodes`:
  - the VKS cluster where the application is deployed
  - the cluster where Postgres is deployed
- **The jump node must reach Postgres directly** on its host and port: `nc -vz <db-host> <port>`.
- Kubeconfig files are copied to the jump node home directory (`~/*.conf`) and are never committed to the repo.
- **The GitHub PAT is only needed to mirror private images.** `adhoc-scripts/signals-s3-export` is private on GHCR, so `docker login ghcr.io` needs a GitHub username and a PAT with `read:packages`, authorized for the organization's SSO. All other images are public. The cluster never uses it, because pods pull from Harbor with the Harbor user.
- **The PAT is not used for schemas.** `fetch-configs.sh` downloads `network.json` from the public `bluedots-schemas` repo without a token. If that repo is made private, set `SCHEMAS_PAT` to a token with `repo` read access. Do not export the Harbor password as `GHCR_PAT` when running `deploy_signals`, because the script would send it to GitHub.

## 2. Jump node

### Tools

All tools must be runnable by the deploy user without sudo. Check each with the command shown; it should print a version.

| Tool | Used for | Check |
|---|---|---|
| `kubectl` | all cluster access and `install.sh` | `kubectl version --client` |
| `helm` (v3) | every `deploy_*` step | `helm version --short` |
| `docker` | mirroring images to Harbor | `docker version` |
| `git` | cloning `bluedots-automation` | `git --version` |
| `psql` (PostgreSQL client) | checking the database and fetching the signalstack org id | `psql --version` |
| `curl` | config fetch and egress checks | `curl --version` |
| `jq` | config fetch (optional, a fallback is used without it) | `jq --version` |
| `nc` | connectivity checks | `nc -h` |
| `python3` | running helper scripts if needed later | `python3 --version` |
| `k9s`, `vim` | optional, for debugging and editing | `k9s version`, `vim --version` |

If `helm` is installed root-only (for example `/usr/local/bin/helm` with mode `rwxr-x---`), the deploy user gets `permission denied`. Install a copy into `~/.local/bin`, or have TCL make it executable for the user.

### Outbound internet access

The jump node must be able to access the following hosts from the internet.

| Host | Needed for |
|---|---|
| `github.com` | cloning `bluedots-automation` |
| `raw.githubusercontent.com` | fetching network configs and schemas during `deploy_signals` and `deploy_aggregator` |
| `api.github.com` | the same config fetch when a token is used |
| `ghcr.io` | source registry for mirroring images |
| `docker.io` | mirroring images that come from Docker Hub, and base images |

- Check each host before starting: `curl -sI https://<host>/` returns an HTTP status and does not hang.

### Check script

Run `prereq-check/check-jumpnode.sh` on the jump node to verify the tools, outbound hosts and Harbor (taken from `IMAGE_REGISTRY` in `env.sh`), and `prereq-check/check-cluster-access.sh [kubeconfig]` to verify the cluster (reachable, can create namespaces, cluster-admin, nodes Ready, Istio installed, pod CIDRs). It prints PASS, FAIL or WARN for each check and gives up on any check that takes more than 15 seconds.

### Permissions

- **Cluster:** the user's kubeconfig files must work against the VKS cluster and the cluster where Postgres is deployed, with temporary cluster-admin on the VKS cluster for namespaces, CRDs and Istio objects. Check: `kubectl --kubeconfig <file> auth can-i '*' '*' --all-namespaces`.
- **Database:** the jump node must reach Postgres on its host and port, and the admin login must work from it. Check: `PGPASSWORD=<password> psql -h <db-host> -p <port> -U <admin-user> -d postgres -c 'select 1'`.
- **Registry:** `docker login` to Harbor works with the Harbor user, and `docker push` is allowed to the project.

## 3. Cluster

### Access and permissions

- **Kubeconfig:** the normal kubeconfig for the VKS cluster, usable from the jump node. With this kubeconfig alone we must be able to create namespaces and deploy everything, with no other credentials or manual steps. Check: `kubectl --kubeconfig <file> get nodes`.
- **Temporary cluster-admin** on that kubeconfig, because the deployment creates namespaces, secrets and cluster-wide objects (CRDs, issuers, ingress and gateway objects). Check: `kubectl auth can-i create namespace` and `kubectl auth can-i '*' '*' --all-namespaces` both return `yes`.
- Any namespace naming or labelling rule on the cluster is shared with us before we deploy.
- Admission policies (for example Gatekeeper) must not block the objects above. If one does, TCL lists the exceptions.
- Admin access can be reduced to the application namespaces once the deployment is done.

### Platform

- **Nodes can pull images from Harbor** with the Harbor user.

### IPs and domains

- **Istio gateway details:** namespace, Service name, internal load balancer IP, and the pod selector label.
- **Pod CIDR(s)** of the cluster, used for Kong `trusted_ips`. Check: `kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}'`.
- **DNS records** for every public hostname, pointing to the public IP that maps to the gateway.
- **Public ports 80 and 443** open from the internet to that gateway. Port 80 is needed for the Let's Encrypt HTTP-01 challenge.

### Network

- **Hairpin NAT** enabled, so pods can reach the cluster's own public hostnames. Without it, logins and certificate checks time out.
- **Outbound access from pods** to these hosts:
  - `acme-v02.api.letsencrypt.org` (HTTPS certificates)
  - `raw.githubusercontent.com` (network config fetched at start-up)
  - the SMTP host on port 587 (email)
  - the SMS provider API host (OTP SMS)
  - `maps.googleapis.com` (Google Maps)
- **The cluster's outbound public IP(s)** are shared with us, so the SMS provider, mail server and Google keys can allow them.

### Check script

Run `prereq-check/check-cluster-pull-egress.sh <kubeconfig>` from the jump node after the images are mirrored. It needs `IMAGE_REGISTRY`, `GHCR_SERVER` and `GHCR_USER` in the environment's `env.sh`, and the Harbor password in `GHCR_PAT`:

```bash
export GHCR_PAT='<harbor-password>'
PG_HOST=<postgres-host> SMS_URL=https://<sms-api-host>/ PUBLIC_HOST=<public-hostname> \
  bash prereq-check/check-cluster-pull-egress.sh <kubeconfig>
```

It creates the namespace `bluedots-prereq-check` (labelled with `NAMESPACE_LABELS` if set) and a pull secret, starts a pod from `<IMAGE_REGISTRY>/curlimages/curl` (listed in `mirror-list.thirdparty.txt`), and waits up to 120 seconds for the pull. From that pod it checks DNS, the outbound hosts above, the SMTP host and port from `global-values.yaml`, and, when set, the SMS URL, the Postgres host on port 5432 and hairpin access to `PUBLIC_HOST`. It deletes the namespace at the end; pass `--keep` to leave it for debugging.

## 4. Database

### Permissions

- **The admin user must have the `SUPERUSER` role.** The deployment uses this login to create the application databases and roles, set their passwords, and create the extensions below. `vector` and `postgis` can only be created by a superuser. `CREATEROLE` and `CREATEDB` is enough only if TCL creates the extensions beforehand.
- Check: `PGPASSWORD=<password> psql -h <db-host> -p <port> -U <admin-user> -d postgres -c "select rolsuper, rolcreaterole, rolcreatedb from pg_roles where rolname = current_user;"`.

### Extensions

- These extensions must be available on the server: `vector` (pgvector), `postgis`, `cube`, `earthdistance` and `pgcrypto`. Check: `psql ... -c "select name from pg_available_extensions where name in ('vector','postgis','cube','earthdistance','pgcrypto');"` returns all five.
