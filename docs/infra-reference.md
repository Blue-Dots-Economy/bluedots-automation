# infra.yaml reference

`infra.yaml` in the instance folder describes the cloud infrastructure. `deploy/provision_infra.sh` reads it; `deploy/deploy_services.sh` reads only `name` and `environment`, to check that the kube context is this instance's cluster; with a cluster of your own, set them to match, use `ALLOW_CONTEXT_MISMATCH=1`, or leave `infra.yaml` out (the check is then skipped). Start from `deploy/template/infra.yaml` and change only what the instance needs.

Each table shows the **default used when the key is missing**. The template sets some keys to a different value; where it does, the template value is listed too.

Sections: [identity](#identity) · [network](#network) · [cluster](#cluster) · [database](#database) · [backup](#backup) · [vpn](#vpn) · [bastion](#bastion) · [storage](#storage) · [aws](#aws)

## Identity

Every resource is named `<name>-<environment>-...`. The cluster is `<name>-<environment>-cluster`.

| Key | Default | Meaning |
|---|---|---|
| `cloud` | `aws` | `aws` or `azure`; must match the cloud passed to `provision_infra.sh <cloud>`. |
| `name` | required | Prefix of every resource. |
| `environment` | required | 1-9 lowercase letters or digits. |
| `region` | required | AWS region, or Azure location. |

## network

| Key | Default | Meaning |
|---|---|---|
| `network.create` | `true` | `false` joins the existing VPC in `vpc_id` instead of creating one, see [Share one VPC between clusters](#share-one-vpc-between-clusters). |
| `network.vpc_id` | `""` | Existing VPC. Required with `create: false`, which also needs at least one private subnet in `subnet_config`. |
| `network.cidr` | `10.0.0.0/16` | VPC range, between /16 and /22. |
| `network.nat_gateway` | `false` (template `true`) | NAT gateways, one per public subnet. Needed when private subnets must reach the internet. With `create: false` it routes this cluster's private subnets through the VPC's existing NAT gateways. |
| `network.ingress_cidrs` | `["0.0.0.0/0"]` | Sources allowed to reach HTTP and HTTPS. |
| `network.subnet_config` | two public subnets (`{}` with `create: false`) | Map of subnets, see below. |

Each entry of `subnet_config` has `type` (`public` or `private`), `availability_zone` (`a`, `b`, ...), `cidr_netnum` and optional `prefix_length`. A subnet is /24 unless `prefix_length` is set; `cidr_netnum` is its block index inside the VPC range. The template defines `public-a`, `public-b`, `private-a`, `private-b` (the two database subnets, /28) and `private-eks-a`, `private-eks-b` (node subnets, /24).

### Share one VPC between clusters

Three ways to use `network`:

| Mode | `infra.yaml` | Use for |
|---|---|---|
| Own VPC | `create: true` with the full `subnet_config` (the template) | A cluster that needs its own network, such as prod |
| Shared VPC stack | `create: true`, `subnet_config` with only the two public subnets, `nat_gateway: true`; run `bash provision_infra.sh aws shared_vpc [plan\|apply\|destroy]`, which applies `network` then the VPN host | The one network several clusters share |
| Join a shared VPC | `create: false`, `vpc_id: <shared vpc>`, `nat_gateway: true`, `subnet_config` with only this cluster's private subnets, `vpn.enabled: false` | Each cluster in the shared VPC |

Keep the RDS security group limited to each cluster's own security group; opening it to the VPC range would let every cluster in the shared VPC reach every database.

A joining cluster creates its own `private-eks-*` (and optional RDS) subnets inside the shared VPC, with their route tables pointing at the shared NAT gateway in the same zone (the first one if its zone has none), and its own security group. It adds `kubernetes.io/cluster/<name>-cluster` to the shared public subnets so load balancers find them, and removes it on destroy. `cidr_netnum` indexes blocks of the VPC's range, and AWS rejects a block that overlaps another subnet in the VPC, so give each cluster its own blocks. `cidr` is ignored; the VPC's own range is used.

```yaml
network:
  create: false
  vpc_id: "vpc-0123456789abcdef0"
  nat_gateway: true
  subnet_config:
    private-eks-a: {type: private, availability_zone: "a", cidr_netnum: 16, prefix_length: 22}
    private-eks-b: {type: private, availability_zone: "b", cidr_netnum: 17, prefix_length: 22}
```

## cluster

| Key | Default | Meaning |
|---|---|---|
| `cluster.version` | required | Kubernetes version (template `1.37`). Raise one minor at a time. |
| `cluster.node_disk_gb` | required | Node disk size (template `40`). |
| `cluster.nodes_min` / `nodes_max` | required | Node count bounds (template `2` / `6`). |
| `cluster.nodes_desired` | unset | Starting node count. |
| `cluster.node_subnets` | `[]` | Subnet keys to pin nodes to. Disks are zone-locked, so a single-node cluster stays in one zone. |
| `cluster.public_endpoint` | AWS `true`, Azure `false` (template `false`) | Cluster API reachable from the internet. On Azure it cannot change after the cluster is created (Azure would recreate the cluster); plan and apply stop with an error. |
| `cluster.private_endpoint` | `false` (template `true`) | Cluster API reachable from inside the VPC. |
| `cluster.storage_class` | `gp3` | StorageClass made the cluster default by `provision_infra.sh <cloud> default_sc`. `gp3` is created if missing; any other must already exist. |

With a private endpoint only, run `kubectl` and `helm` from the VPN or the bastion.

The `vpc-cni`, `coredns`, `kube-proxy` and EBS CSI add-ons follow AWS's default version for `cluster.version`, so a later `eks apply` can also upgrade them. Read the plan before applying.

## database

| Key | Default | Meaning |
|---|---|---|
| `database.enabled` | `true` | `false` skips RDS. Then set `postgresql.enabled: true` in `common-services-overrides.yaml` for in-cluster Postgres. |
| `database.version` | `17` | PostgreSQL major version. |
| `database.storage_gb` | `20` | Initial storage. On Azure it is read at creation only; the server grows by itself after that. |
| `database.max_storage_gb` | `0` (template `50`) | Storage autoscaling cap; `0` disables it. |
| `database.multi_az` | `false` | `true` for high availability. |
| `database.backup_days` | `7` | Automated backup and point-in-time-restore window. |
| `database.deletion_protection` | `true` | Set `false` on throwaway instances or the database cannot be destroyed. On Azure, `provision_infra.sh` and a direct `terragrunt destroy` of `postgres` refuse the destroy; set `false` and destroy again. If Azure still reports the delete lock, wait a minute and retry. |
| `database.skip_final_snapshot` | `false` | `true` skips the snapshot kept on destroy. |
| `database.force_ssl` | `false` | Require TLS for connections. |
| `database.subnet_keys` | `[]` | `subnet_config` keys the DB subnet group is built from. Empty uses every private subnet. Set it only on a new database: changing it on a live one fails if the instance sits in a subnet being removed. |
| `database.admin_username` | `postgres` (Azure `pgadmin`) | Admin user. On Azure it cannot change after the server is created. The admin password is `global.secrets.postgres.adminPassword` in `secrets.yaml`. |

## backup

Cluster backups (state and volumes). The database has its own backups.

| Key | Default | Meaning |
|---|---|---|
| `backup.enabled` | `false` (template `true`) | Whole-instance runs skip the backup unit unless `true`. |
| `backup.schedule` | required when enabled | Cron, UTC. Prod daily `cron(30 18 ? * * *)`; dev weekly `cron(30 18 ? * SUN *)`. |
| `backup.retention_days` | required when enabled | Days each recovery point is kept (template `30`). |
| `backup.min_retention_days` / `max_retention_days` | `7` / `35` | Vault lock floor and ceiling. `retention_days` must sit between them. |
| `backup.vault_lock` | `true` | `false` creates the vault without the retention lock, so destroy needs no lock-removal permission. Use `false` on throwaway instances. |
| `backup.force_destroy` | `false` | `true` (throwaway instances): destroying the unit also deletes its recovery points. A lock still blocks deleting points inside the retention window. |
| `backup.start_window` / `completion_window` | `60` / `300` | Minutes. |
| `backup.include_s3` | `false` | Also back up S3. |

A locked vault can only be removed by someone allowed `backup:DeleteBackupVaultLockConfiguration`.

## vpn

| Key | Default | Meaning |
|---|---|---|
| `vpn.enabled` | `true` | `false` skips the VPN host in whole-instance runs. |
| `vpn.ingress_cidrs` | `["0.0.0.0/0"]` | Sources allowed to reach the VPN port. Each user's certificate is the access control. |
| `vpn.authorized_keys` | `bastion.authorized_keys` | SSH public keys for the VPN host only. Written at first boot; later edits do not reach the running host (edit its authorized_keys by hand). |
| `vpn.admin_ingress_cidrs` | `[]` | SSH and admin UI. The VPC is always allowed; add a public CIDR only to bootstrap. |

## bastion

| Key | Default | Meaning |
|---|---|---|
| `bastion.enabled` | `true` | `false` skips the bastion in whole-instance runs. |
| `bastion.authorized_keys` | `[]` | SSH public keys for the bastion, and for the VPN host unless `vpn.authorized_keys` is set. Written at first boot; later edits do not reach the running host (edit its authorized_keys by hand). |

## storage

| Key | Default | Meaning |
|---|---|---|
| `storage.buckets` | required | Map of buckets. Bucket name is `<name>-<environment>-<account_id>-<key>`. Each has `type` (`private`) and `cors_enabled`. |
| `storage.app_bucket_key` | `public` | Which bucket key is the app bucket (bulk uploads, campaign exports). |
| `storage.cors_max_age_seconds` | `3000` | CORS cache time. |
| `storage.bulk_upload_retention_days` | `30` | Days bulk-upload files are kept. |
| `storage.abort_incomplete_multipart_days` | `7` | Days before incomplete multipart uploads are aborted. |

## aws

| Key | Default | Meaning |
|---|---|---|
| `aws.permissions_boundary_policy_name` | none | IAM policy attached as the permissions boundary to every role the code creates. Create it once per account with `scripts/create-permissions-boundary.sh --name <PolicyName>`. |
| `aws.node_instance_type` | required | Node type (template `m6a.xlarge`). Changing it replaces the node group. |
| `aws.node_capacity_type` | `ON_DEMAND` | Or `SPOT`. |
| `aws.ebs_csi_addon_version` | default for `cluster.version` | Pin the EBS CSI add-on version. |
| `aws.database_instance_class` | `db.t4g.micro` | RDS size. |
| `aws.vpn_instance_type` | `t3.small` | VPN host size. |
| `aws.bastion_instance_type` | `t3.medium` | Bastion size. Smaller sizes run out of memory on `helm template`. |
| `aws.key_pair_name` | none | Optional EC2 key pair; not needed with `bastion.authorized_keys`. |
| `aws.service_account_subjects` | `system:serviceaccount:app:app-sa` (matches no real account) | Kubernetes service accounts allowed to use the app IAM role (S3). The template lists the aggregator api, aggregator worker and s3-export accounts; keep them. |
| `aws.cloudwatch.enabled` | `false` | Ship cluster control-plane logs to CloudWatch. |
| `aws.cloudwatch.log_types` | `[api, controllerManager, scheduler]` | Also available: `audit`, `authenticator`. |
| `aws.cloudwatch.log_retention_days` | `30` | Log retention. |

## azure

Read when `cloud: azure`; the block is in the same `infra.yaml`. The cloud-neutral sections keep their meaning, with these differences: `region` is an Azure location, the subnets come from `azure.subnet_config` (each with a `type` of `public`, `aks`, `postgres` or `private`, no `availability_zone`) and `network.subnet_config` is ignored, `cluster.storage_class` is an AKS class such as `managed-csi-premium`, `backup.schedule` is an ISO 8601 repeating interval (`R/2025-01-01T18:30:00+00:00/P1D`), and the AWS-only keys (`cluster.private_endpoint`, `backup.min/max_retention_days`, windows, `include_s3`) are ignored.

| Key | Default | Meaning |
|---|---|---|
| `azure.subscription_id` | required | Subscription everything is created in. |
| `azure.resource_group` | `<name>-<environment>-rg` | Resource group of the instance. |
| `azure.create_resource_group` | `true` | `false` when the resource group already exists. |
| `azure.subnet_config` | none | Subnets of the VNet; needs one `aks` subnet, and a `postgres` subnet when `database.enabled`. |
| `azure.node_vm_size` | `Standard_D4as_v5` | Node size. |
| `azure.zones` | `[]` | Availability zones for the nodes. |
| `azure.database_sku` | `B_Standard_B1ms` | Flexible Server size; HA (`database.multi_az`) needs General Purpose or larger. |
| `azure.database_zone` | any | Zone of the Flexible Server. |
| `azure.vpn_vm_size` | `Standard_B2s` | VPN host size. |
| `azure.bastion_vm_size` | `Standard_B2ms` | Bastion size. |
| `azure.storage_replication` | `ZRS` | App storage account replication; `LRS` in regions without zones. |
| `azure.api_authorized_cidrs` | `[]` | IP ranges allowed to reach the cluster API when `cluster.public_endpoint` is `true`; `[]` allows any IP. The NAT gateway's IPs are added automatically so the nodes keep access; with an existing VNet (no NAT gateway here), add the nodes' outbound IP yourself. |
| `azure.admin_group_object_ids` | `[]` | Entra ID groups with cluster admin and Key Vault Crypto Officer on the cluster's key vault. Everyone who runs `provision_infra.sh` (people and CI) must be a member; with `[]` only the first deployer can plan or apply `aks`. |
| `azure.service_account_subjects` | aggregator api and worker | Service accounts federated to the app identity (Blob access). |
| `azure.monitor.enabled` | `true` | Container Insights and control-plane logs to Log Analytics. |
| `azure.monitor.log_retention_days` | `30` | Log retention. |
| `azure.tags` | `{}` | Extra tags on every resource. |

On Azure the parts are `network`, `aks`, `storage`, `identity` (app managed identity), `postgres`, `backup`, `bastion`, `pritunl` and `output-file`.

## Which part reads what

| Part | Reads |
|---|---|
| `network` | `network.*` |
| `eks` | `cluster.*`, `aws.node_*`, `aws.ebs_csi_addon_version`, `aws.cloudwatch.*` |
| `iam` | `aws.permissions_boundary_policy_name`, `aws.service_account_subjects` |
| `storage` | `storage.*`, `global.aggregator_host` (S3 CORS origin) and `global.campaignExportExpiryDays` from `global-values.yaml` |
| `rds` | `database.*`, `aws.database_instance_class` |
| `backup` | `backup.*` |
| `bastion` | `bastion.*`, `aws.bastion_instance_type`, `aws.key_pair_name` |
| `pritunl` | `vpn.*`, `aws.vpn_instance_type` |
| `output-file` | `database.enabled`, and from `global-values.yaml` `signals_public_hosts`, `signals_host_bindings` and `network`; writes `cloud-values.yaml` |

After changing a key, plan and apply only that part: `bash provision_infra.sh aws <part> plan`, then `apply`. If the change affects what the services read (hosts, bucket, database host), run `bash provision_infra.sh aws output-file apply` and redeploy the affected releases.
