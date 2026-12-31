# Deploying Blue Dots on Azure

This guide is for anyone who wants to create the Blue Dots infrastructure on Azure and deploy the services on it, starting from an empty subscription. It uses the same scripts and instance folder as AWS; only the `infra.yaml` settings and a few commands differ. For every `infra.yaml` key see [infra-reference.md](infra-reference.md); for the app settings see [services-reference.md](services-reference.md).

## What gets created

| Part | Azure resources |
|---|---|
| `network` | Resource group, VNet with public, AKS and Postgres subnets, NAT gateway, network security groups |
| `aks` | Private AKS cluster (Entra ID sign-in, Azure RBAC), Key Vault key that encrypts Kubernetes Secrets |
| `storage` | Storage account and Blob container for app files (Entra ID access only) |
| `identity` | Managed identity the aggregator pods use to reach Blob storage (workload identity) |
| `postgres` | Azure Database for PostgreSQL Flexible Server in a private subnet, with a delete lock |
| `backup` | Azure Backup for AKS (vault, cluster extension, snapshot resource group); optional |
| `bastion` | Linux VM inside the VNet with kubectl, helm and az, for running deploys |
| `pritunl` | VPN server with a public IP, the way in to the private network |
| `output-file` | Writes `cloud-values.yaml`, which connects the infra to the Helm charts |

The OpenTofu state lives in its own storage account, in `<name>-<environment>-tfstate-rg`, created on the first run.

## Before you start

**Tools** on the machine you run from: `az`, `kubelogin`, `tofu` (1.10+), `terragrunt` (0.90+), `kubectl`, `helm` (3.13+), `yq` v4, `jq`, `openssl`, `python3`, `curl`, `bash` 4+.

**Azure access** for whoever runs the infra step:
- **Contributor** on the subscription, plus one of **Owner**, **User Access Administrator** or **Role Based Access Control Administrator**, because the code creates role assignments.
- Membership of an Entra ID group whose object id goes in `azure.admin_group_object_ids`. That group gets cluster admin and access to the cluster's Key Vault. Put every operator and the CI identity in it; with no group, only the first person who applies can manage the cluster afterwards.

**Also have ready:** the hostnames you will serve, control of their DNS, and SSH public keys for the people who need the bastion and VPN host.

## 1. Create the instance folder

```bash
cd bluedots-automation/deploy
cp -r template my-azure-cluster
export INSTANCE_DIR=$PWD/my-azure-cluster
```

`INSTANCE_DIR` must be exported in every shell you use below, as a full path (step 5 runs commands from another folder). The folder is git-ignored; keep a backup of it, because it holds `secrets.yaml`.

## 2. Fill in `infra.yaml`

Change at least these keys; the rest have working defaults.

| Key | Set to |
|---|---|
| `cloud` | `azure` |
| `name`, `environment` | Prefix of every resource, e.g. `bluedots` and `prod` (environment: 1-9 lowercase letters or digits) |
| `region` | An Azure location, e.g. `centralindia` |
| `azure.subscription_id` | Your subscription id |
| `azure.admin_group_object_ids` | The Entra ID group from "Before you start" |
| `azure.zones` | `["1", "2"]`, or `[]` where the region has no zones (then also `azure.storage_replication: LRS`) |
| `azure.database_sku` | `B_Standard_B1ms` for dev; a `GP_Standard_...` size for production, with `database.multi_az: true` for high availability |
| `cluster.storage_class` | `managed-csi-premium` |
| `cluster.public_endpoint` | Leave `false`. The cluster API is then private and reached over the VPN or from the bastion. It cannot be changed once the cluster exists |
| `bastion.authorized_keys` | Your team's SSH public keys |
| `backup.schedule` | ISO 8601, e.g. `R/2025-01-01T18:30:00+00:00/P1D`, when `backup.enabled` is `true` |
| `vpn.admin_ingress_cidrs` | Your public IP (`x.x.x.x/32`) for the one-time VPN setup; remove it afterwards |

The AWS-only blocks (`aws:`, `network.subnet_config`) are ignored on Azure; the subnets come from `azure.subnet_config`.

## 3. Fill in the other instance files

- `monitoring-overrides.yaml`: set `_storage_class` to `managed-csi-premium`.
- `global-values.yaml`: edit the anchors at the top, hostnames first. Also set `_campaign_manager_redirect_uris` (for example `https://<aggregator host>/campaign-manager/callback`): `deploy_keycloak` fails while it is empty, even when Campaign Manager is off.
- `secrets.yaml`: generate it, then type in the `UPDATE_THIS_VALUE` entries for the features you use (SMTP, SMS, maps keys):

```bash
bash generate_secrets.sh
```

The Postgres admin password it generates already meets Azure's rules.

## 4. Create the infrastructure

```bash
az login
az account set --subscription <subscription-id>
bash provision_infra.sh azure plan
bash provision_infra.sh azure apply
```

The first run creates the state storage account. Read the plan before applying. The apply ends by writing `cloud-values.yaml` into the instance folder.

To run one part, e.g. after changing its settings: `bash provision_infra.sh azure <part> plan`, then `apply`. Parts: `network`, `aks` (or `cluster`), `storage`, `identity`, `postgres` (or `database`), `output-file`, `backup`, `bastion`, `pritunl` (or `vpn`).

## 5. Set up the VPN (once)

The VPN host runs Pritunl. Get its addresses from the state:

```bash
source "$INSTANCE_DIR/tf.sh"
(cd ../infra/azure/units/pritunl && terragrunt output public_ip)
(cd ../infra/azure/units/bastion && terragrunt output private_ip)
```

SSH to the VPN host as `azureuser` on its public IP, finish the Pritunl setup there (`sudo pritunl setup-key`, then open `https://<public-ip>` in a browser), create an organisation, a user per person and a server, and share each user's profile. On the server, set the port to **1194** (Pritunl picks a random one, and the firewall opens only 1194), and add a route for the VNet range (`network.cidr`, `10.0.0.0/16` by default). Attach the organisation and start the server. Then remove your IP from `vpn.admin_ingress_cidrs` and run `bash provision_infra.sh azure pritunl apply`.

## 6. Connect to the cluster

Connect the VPN first. Then either work from the bastion (`ssh azureuser@<bastion-private-ip>`; its kubeconfig is set up automatically a few minutes after it is created; clone this repo there, copy your instance folder into `deploy/` and export `INSTANCE_DIR` again before step 7), or from your laptop:

```bash
bash provision_infra.sh azure grant_admin        # gives you cluster admin; or <object-id> for someone else, --list to see who has it
az aks get-credentials -g <name>-<environment>-rg -n <name>-<environment>-cluster --public-fqdn
kubelogin convert-kubeconfig -l azurecli
kubectl get nodes
bash provision_infra.sh azure default_sc         # makes managed-csi-premium the default StorageClass
```

`--public-fqdn` gives your laptop a DNS name it can resolve; it still points at the cluster's private address, so it only works on the VPN.

## 7. Deploy the services

```bash
bash deploy_services.sh lint
bash deploy_services.sh preflight
bash deploy_services.sh deploy_all_services
```

This installs monitoring, common-services, Keycloak, notification-service, Signals, search and the aggregator, in that order.

**Point DNS at the cluster.** Azure's load balancer gets an IP address, so create an **A record** for each hostname in `global-values.yaml`:

```bash
kubectl -n common-services get svc common-services-kong-proxy -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
```

Certificates are issued once DNS resolves.

**Set the aggregator org id:** run `bash ../scripts/get-signalstack-org-id.sh`, put the id in `global-values.yaml` under `global.signalstack.actingOrgId`, then `bash deploy_services.sh deploy_aggregator`.

**Verify:**

```bash
helm list -A
kubectl get pods -A | grep -v Running | grep -v Completed
kubectl get certificate -A        # READY should be True
curl -sI https://<your-signals-host>/ | head -1
```

## Day-2 changes

| Change | How |
|---|---|
| Add or remove an SSH key | Edit `bastion.authorized_keys`, then `bash provision_infra.sh azure bastion apply` and `... pritunl apply`. The VMs are updated in place |
| Upgrade Kubernetes | Raise `cluster.version` one minor version at a time, then `... aks apply`. The nodes follow the control plane |
| Change hostnames | Edit `global-values.yaml`, run `... output-file apply`, plus `... storage apply` when `_aggregator_host` changed (Blob CORS), then redeploy keycloak, signals, search and the aggregator (and monitoring for `_grafana_host`) |
| Give someone cluster access | Add them to the admin group, or `bash provision_infra.sh azure grant_admin <object-id>` |
| Public or private cluster API | Not possible in place; Azure would rebuild the cluster, so the plan stops with an error |

## Removing an instance

1. `bash deploy_services.sh cleanup_all_services` removes the apps.
2. To delete the database too, set `database.deletion_protection: false` in `infra.yaml`. While it is on, every destroy that would delete the database is refused.
3. Connect the VPN and run `bash provision_infra.sh azure destroy`.

If backups were on and snapshots remain, the `<resource group>-backup-snapshots` resource group blocks the backup destroy; delete the snapshots first. The Key Vault name stays reserved for 7 days after deletion.

## Known limitations

- The aggregator and s3-export speak S3 only, so bulk uploads and campaign exports do not work on Azure until those apps support Blob storage.
- Amazon SES has no Azure equivalent; use SMTP for email.
- This setup has been checked with validation, rendering and mock plans, not yet against a real subscription. Run it on a test subscription before production.
