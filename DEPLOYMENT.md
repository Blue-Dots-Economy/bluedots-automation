# Blue Dots Economy: deployment guide

Two parts: [create the infra](#part-1-create-the-infra) and [deploy the services](#part-2-deploy-the-services). Every command runs from the `deploy` folder.

Configuration references: [infra.yaml](docs/infra-reference.md) · [global-values.yaml and the overrides files](docs/services-reference.md) · one README per chart under `helm/`.

## Before you start

Tools: `bash`, `git`, `aws` (v2), `tofu` (1.10 or newer), `terragrunt` (0.90+), `kubectl`, `helm` (3.13+), `yq` (v4), `jq`, `openssl`, `python3` (the infra step writes `cloud-values.yaml` with it), `curl` (fetching the app configs).

You also need AWS credentials that can create VPC, EKS, IAM, S3 and RDS resources, control of the DNS for your hostnames, SMTP credentials, and a GHCR token (`read:packages`) only if an image is private.

```bash
git clone https://github.com/Blue-Dots-Economy/bluedots-automation.git
cd bluedots-automation/deploy
export AWS_PROFILE=<your-aws-profile>
aws sts get-caller-identity          # confirm the credentials work
```

What gets deployed, in this order:

| # | Release | Namespace | What it is |
|---|---|---|---|
| 1 | `monitoring` | `monitoring` | Prometheus, Grafana, Loki, Alertmanager |
| 2 | `common-services` | `common-services` | Kong ingress, cert-manager, Redis, Postgres (when there is no RDS), database bootstrap |
| 3 | `keycloak` | `common-services` | Shared login for both apps |
| 4 | `notification-service` | `bd-notifications` | Email and SMS delivery |
| 5 | `signals` | `signals` | Signals api and ui |
| 6 | `search` | `bd-discover` | Search api |
| 7 | `aggregator` | `aggregator` | Aggregator web, api, worker |
| 8 | `campaign-manager` | `campaign-manager` | Off by default |
| 9 | `sunbird-rc` | `sunbird-rc` | Profile verification (identity service and Vault); off by default |
| - | `s3-export` | `s3-export` | Off by default, deployed on its own |

---

# Part 1: Create the infra

## 1. Create the instance folder

```bash
cp -r template my-dev-cluster        # a name ending in -cluster is git-ignored
export INSTANCE_DIR=my-dev-cluster
```

Edit `$INSTANCE_DIR/infra.yaml` (every key is in the [infra.yaml reference](docs/infra-reference.md)):

- `name`, `environment`, `region`: every resource is named `<name>-<environment>-...`
- `database.enabled`: `false` skips RDS (then set `postgresql.enabled: true` in `common-services-overrides.yaml`)
- `backup.enabled`, `vpn.enabled`, `bastion.enabled`: `false` skips that part
- `bastion.authorized_keys`: SSH public keys of the people who need access
- `cluster.public_endpoint`: `true` if you will run `kubectl` from outside the VPC

Set the hosts before step 3, in `$INSTANCE_DIR/global-values.yaml`: `_signals_public_hosts`, `_aggregator_host`, `_grafana_host`. The infra step copies the signals hosts into `cloud-values.yaml`. Also set `_campaign_manager_redirect_uris` (for example `https://<aggregator host>/campaign-manager/callback`): `deploy_keycloak` fails while it is empty, even when Campaign Manager is off.

## 2. Generate the secrets

```bash
bash generate_secrets.sh
```

Open `$INSTANCE_DIR/secrets.yaml` and replace the `UPDATE_THIS_VALUE` entries you need (SMTP, SMS, map keys, ...). Leave the ones for features you do not use.

## 3. Create the infra

```bash
bash provision_infra.sh aws plan
bash provision_infra.sh aws apply
```

The state bucket is created on the first run. `$INSTANCE_DIR/cloud-values.yaml` is written when it finishes. If the hosts or the database settings change later, refresh it:

```bash
bash provision_infra.sh aws output-file apply
```

## 4. Give yourself cluster access, connect, and set the default StorageClass

```bash
bash provision_infra.sh aws grant_admin        # cluster-admin for the IAM role you are running as
aws eks update-kubeconfig --name <name>-<environment>-cluster --region <region>
bash provision_infra.sh aws default_sc
```

To give someone else access: `bash provision_infra.sh aws grant_admin <principal-arn>`. List the current entries with `--list`. With a private endpoint, connect to the VPN or use the bastion first.

## Share one VPC between clusters (optional)

By default every instance builds its own VPC and NAT gateways. To run several dev or UAT clusters in one VPC, create the VPC once as its own instance and run `bash provision_infra.sh aws shared_vpc apply` (the network, then the VPN host). Each cluster then sets `network.create: false` and the shared `vpc_id`, lists only its own private subnets, and turns `vpn.enabled` off. Details and an example are in the [infra.yaml reference](docs/infra-reference.md#share-one-vpc-between-clusters). Keep prod in its own VPC.

## Change or destroy one part

```bash
bash provision_infra.sh aws <part> plan|apply|destroy
```

Parts: `network`, `iam`, `eks` (or `cluster`), `storage`, `rds` (or `database`), `output-file`, `backup`, `bastion`, `pritunl` (or `vpn`). A part you name runs even when its `enabled` is `false`. Look at the plan before applying: a replace or destroy on the database, node group or a bucket needs a second pair of eyes.

## Destroy everything

```bash
bash provision_infra.sh aws destroy
```

It first deletes the cluster's LoadBalancer Services (it asks to confirm; `AUTO_APPROVE=1` skips the question), then destroys the parts that are switched on. The state bucket and the final database snapshot are not removed; delete them by hand. With `backup.force_destroy: false` (the template default) the backup part keeps its recovery points and the destroy stops at it while points remain. On throwaway instances set `force_destroy: true` and `vault_lock: false`: then destroying the backup part also deletes its recovery points, which a lock would refuse until they pass their retention. Remove the services first with `cleanup_all_services` if you want a clean teardown.

## On Azure

Step-by-step guide to creating the infrastructure and deploying the services on Azure: [docs/azure-deployment.md](docs/azure-deployment.md).

The same steps with `azure` in place of `aws`. Tools: `az` (logged in with `az login`) and `kubelogin` instead of `aws`. Whoever runs `provision_infra.sh` needs Contributor plus Owner, User Access Administrator or Role Based Access Control Administrator on the subscription (the code creates role assignments), and must be in a group listed in `azure.admin_group_object_ids`, or only the first person to apply can manage the cluster's key vault.

1. In `infra.yaml` set `cloud: azure`, `azure.subscription_id`, `region` (an Azure location such as `centralindia`), `cluster.storage_class: managed-csi-premium`, `bastion.authorized_keys`, and, with backup on, an ISO 8601 `backup.schedule`. The subnets come from `azure.subnet_config`. In `monitoring-overrides.yaml` set `_storage_class` to `managed-csi-premium`.
2. `bash provision_infra.sh azure plan`, then `bash provision_infra.sh azure apply` (the cloud you name must match `cloud:` in `infra.yaml`). The state storage account is created on the first run, in its own resource group.
3. `bash provision_infra.sh azure grant_admin`, then `az aks get-credentials -g <name>-<environment>-rg -n <name>-<environment>-cluster` (add `--public-fqdn` when `cluster.public_endpoint` is `false`, and connect the VPN first) and `kubelogin convert-kubeconfig -l azurecli`, then `bash provision_infra.sh azure default_sc`.

Parts: `network`, `aks` (or `cluster`), `storage`, `identity`, `postgres` (or `database`), `output-file`, `backup`, `bastion`, `pritunl` (or `vpn`). `cloud-values.yaml` gets the workload identity client id, the Blob storage account and container, the Postgres host and admin user, and the Kong settings Azure's load balancer needs (no PROXY protocol). The bastion fetches its kubeconfig by itself once its cluster roles apply (a few minutes after `bastion apply`; `systemctl status aks-kubeconfig` shows progress). Destroying `backup` leaves the snapshot resource group `<resource group>-backup-snapshots` if it still holds snapshots; delete them first. The aggregator and s3-export images still talk to S3 only, so bulk uploads and campaign exports do not work on Azure until those apps support Blob storage.

---

# Part 2: Deploy the services

```bash
export INSTANCE_DIR=my-dev-cluster
```

Files in `$INSTANCE_DIR` (details in the [services reference](docs/services-reference.md)):

- `global-values.yaml`: hosts, network, SMTP and other settings (edit the anchors at the top)
- `global-images.yaml`: image tags (for a private image set `imagePullSecret.private: true`)
- `secrets.yaml`: generated by `generate_secrets.sh`; add `ghcr_username` and `ghcr_pat` for private images
- `cloud-values.yaml`: written by the infra step (signals hosts, database host, bucket, IAM role); after changing the hosts in `global-values.yaml`, run `bash provision_infra.sh aws output-file apply`. If the infra already exists, fill it in by hand
- `<release>-overrides.yaml`: per-release settings

### Infra you already have

Skip Part 1 and fill in what it would have written:

- `cloud-values.yaml`: `s3.region` and `s3.bucket`; `database.host` (the campaign-manager database); `cloud.postgres.host` for a managed or existing database (leave it out for in-cluster Postgres); the `cloud.signals` keys as their comments say.
- Not on AWS: remove `cloud.iam.appRoleArn` from `cloud-values.yaml`. That role is how the apps reach S3; without it the aggregator needs `global.secrets.aws.accessKeyId` and `global.secrets.aws.secretAccessKey` in `secrets.yaml`. `s3-export` supports only the role, so it cannot reach S3 there; leave it undeployed.
- `infra.yaml`: the deploy checks that `<name>-<environment>-cluster` is part of your kube context name. Set `name` and `environment` to match, run with `ALLOW_CONTEXT_MISMATCH=1`, or delete `infra.yaml` from the instance folder (the check is then skipped).
- Storage: the cluster needs a default StorageClass, and `_storage_class` in `monitoring-overrides.yaml` must name one that exists (the template says `gp3`).
- DNS (step 3): if the load balancer reports an IP instead of a hostname, create A records instead of CNAMEs.

## 1. Check

```bash
bash deploy_services.sh lint          # the charts and scripts are well-formed; needs no cluster
bash deploy_services.sh preflight     # tools, cluster, secrets and cloud-values are in place
```

## 2. Deploy everything

```bash
bash deploy_services.sh deploy_all_services
```

This runs `preflight`, creates the namespaces and the image pull secret, then deploys every release in the deploy order (monitoring through sunbird-rc), and finishes with `fix_acme_issuer_uri`. `s3-export` is not part of it: `bash deploy_services.sh deploy_s3_exporter`. With `_exchange_enabled: true` it also runs `deploy_exchange_layer` after search; OpenBao's first bring-up must be done by hand once, as `helm/exchange/README.md` describes, so do that before the first `deploy_all_services` of an exchange instance.

## 3. Point DNS at the cluster

```bash
kubectl -n common-services get svc common-services-kong-proxy -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
```

Create a CNAME for each hostname in `global-values.yaml` pointing at that address (an A record when the load balancer reports an `ip` instead of a `hostname`). Certificates are issued once DNS resolves.

## 4. Set the aggregator org id

Campaigns sent by the network admin fail until this is set. The id exists only after signals has seeded its database.

```bash
bash ../scripts/get-signalstack-org-id.sh
```

Put the printed id in `$INSTANCE_DIR/global-values.yaml` under `global.signalstack.actingOrgId`, then:

```bash
bash deploy_services.sh deploy_aggregator
```

## 5. Verify

```bash
helm list -A
kubectl get pods -A | grep -v Running | grep -v Completed
kubectl get certificate -A            # READY should be True
curl -sI https://<your-signals-host>/ | head -1
```

## Deploy one release

```bash
bash deploy_services.sh deploy_signals
```

Also: `deploy_monitoring`, `deploy_common_services`, `deploy_keycloak`, `deploy_notification_service`, `deploy_search`, `deploy_aggregator`, `deploy_campaign_manager`, `deploy_sunbird_rc`, `deploy_s3_exporter`, `deploy_exchange_layer` (or its steps: `deploy_external_secrets`, `deploy_openbao`, `configure_exchange_vault`, `deploy_exchange`). Functions can be chained in one call. To change one value for one run: `EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" bash deploy_services.sh deploy_signals`.

## Change a running instance

| Change | Edit | Then run |
|---|---|---|
| App setting | `global-values.yaml` or `<release>-overrides.yaml` | `deploy_<release>` for each release that uses it |
| Image tag | `global-images.yaml` | `deploy_<release>` |
| Secret | `secrets.yaml` | `deploy_<release>` for each release that reads it |
| Hostnames | `_signals_public_hosts`, `_aggregator_host`, `_grafana_host` | `bash provision_infra.sh aws output-file apply`, plus `bash provision_infra.sh aws storage apply` when `_aggregator_host` changed (S3 CORS). Then `deploy_keycloak deploy_signals deploy_search deploy_aggregator` (and `deploy_monitoring` for `_grafana_host`) |
| Infrastructure | `infra.yaml` | `bash provision_infra.sh aws <part> plan`, then `apply` |

Roll back a release:

```bash
helm -n signals history signals
helm -n signals rollback signals <revision>
```

Then restore the edited file so the next deploy does not reapply the change. Infrastructure changes have no one-command undo, which is why you read the plan first.

Some releases change data that lives outside the charts and have their own runbook; follow it instead of a plain deploy: [user-id-claim-rollout-runbook.md](docs/user-id-claim-rollout-runbook.md), [unified-keycloak-migration-runbook.md](docs/unified-keycloak-migration-runbook.md).

## Remove the services

```bash
bash deploy_services.sh cleanup_all_services
```

This uninstalls aggregator, exchange, openbao (release only; its namespace, volume and unseal key are kept), external-secrets, search, signals, notification-service, keycloak, common-services and monitoring and deletes their namespaces, including the databases and volumes inside them. It shows the kube context and asks you to type `yes` first (`AUTO_APPROVE=1` skips the question); the `destroy_<release>` functions ask the same. `campaign-manager` and `s3-export` are not covered; remove them with `helm uninstall`.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `INSTANCE_DIR is not set` | The folder is not exported | `export INSTANCE_DIR=<instance folder>` |
| `kube context ... is not this instance's cluster` | `kubectl` points at another cluster than `<name>-<environment>-cluster` from `infra.yaml` | `aws eks update-kubeconfig ...`; if the cluster is named differently, `ALLOW_CONTEXT_MISMATCH=1` |
| `cluster unreachable` | No kubeconfig, or a private endpoint with no VPN | `aws eks update-kubeconfig ...`; connect to the VPN or the bastion |
| `cloud-values.yaml not found`, or `global.s3.bucket is empty` | The infra step has not run | `bash provision_infra.sh aws`, or fill the file in by hand |
| `secrets.yaml ... not generated` | Secrets were not generated | `bash generate_secrets.sh` |
| PVCs stuck `Pending` | No default StorageClass | `bash provision_infra.sh aws default_sc` |
| A secret edit had no effect | The release was not redeployed | `deploy_<release>` |
| Pods `ImagePullBackOff` on a private image | No pull secret in that namespace | Set `imagePullSecret.private: true`, add `ghcr_username` and `ghcr_pat` to `secrets.yaml`, run `bash deploy_services.sh create_image_pull_secret` |
| Certificate not `True` | DNS not pointing at the load balancer yet | Finish step 3, then `kubectl get challenge -A` |
| Certificate stuck, DNS correct | cert-manager issue #7846 | `bash deploy_services.sh fix_acme_issuer_uri` |
| Pod `Pending`, `volume node affinity conflict` | The disk is in a different zone from the node | Pin nodes with `cluster.node_subnets` (see the [infra.yaml reference](docs/infra-reference.md)) |
| `helm upgrade` times out | A pod never became healthy | `kubectl -n <namespace> get pods` while it waits; the real error is there |
| Campaigns sent by the network admin fail | `actingOrgId` not set | Part 2, step 4 |
| `aws destroy` fails deleting the VPC or subnets | A load balancer or its security group made by Kubernetes is left | Delete the LoadBalancer Services first (`destroy` does this when the cluster is reachable), then remove the leftover `k8s-elb-*` security group |

## Overridable variables

Set before the script: `SECRETS_FILE`, `CLOUD_VALUES`, `GLOBAL_VALUES`, `GLOBAL_IMAGES`, `GLOBAL_RESOURCES`, `PINNACLE_TEMPLATES`, `EXTRA_HELM_ARGS`; namespaces `CS_NS`, `KC_NS`, `NOTIF_NS`, `SIGNALS_NS`, `SEARCH_NS`, `AGG_NS`, `MON_NS`, `CM_NS`, `S3E_NS` (the exchange layer's `external-secrets`, `openbao` and `exchange` namespaces are fixed); release names `CS_REL`, `KC_REL`, `NOTIF_REL`, `SIGNALS_REL`, `SEARCH_REL`, `AGG_REL`, `MON_REL`, `CM_REL`, `S3E_REL`, `EX_REL` (`external-secrets` and `openbao` are fixed); OpenBao `OPENBAO_POD`, `OPENBAO_ENV` (default: the instance folder name), `OPENBAO_UNSEAL_KEY_FILE`, `OPENBAO_INIT_OUT`.
