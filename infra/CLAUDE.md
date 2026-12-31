# CLAUDE.md — infra (infra provisioning)

Guidance for the OpenTofu/Terragrunt half of the repo. Read the root `CLAUDE.md` first. `DEPLOYMENT.md` is the end-to-end guide; [`docs/infra-reference.md`](../docs/infra-reference.md) is the reference for every `infra.yaml` key and default — this file does not repeat it. This file covers the infra layer's structure and gotchas.

## Layout

The code is shared by every instance and lives in `infra/aws/`; an instance is a folder `deploy/<name>-cluster/` (git-ignored), copied from `deploy/template/`. Scripts are run from `deploy/` with `INSTANCE_DIR` exported, e.g. `export INSTANCE_DIR=deploy/dev-cluster; cd deploy; bash provision_infra.sh aws plan`.

- **`infra/aws/units/<part>/terragrunt.hcl`** — one unit per part (`network eks iam storage rds backup bastion pritunl output-file`); the folder names are what `provision_infra.sh aws <part>` accepts (aliases: `cluster`=eks, `database`=rds, `vpn`=pritunl). `units/root.hcl` generates the S3 backend and keeps `.terragrunt-cache/` under the instance folder.
- **`infra/aws/_common/<part>.hcl`** — each unit's wiring: reads `$INSTANCE_DIR/infra.yaml` (and `global-values.yaml` for `storage` and `output-file`), declares the `dependency` blocks and passes inputs.
- **`infra/aws/modules/<part>/`** — the OpenTofu modules.
- **`infra/aws/scripts/`** — `create_tf_backend.sh`, `gp3-sc.yaml`, `grant-cluster-admin.sh`, `aws-backup/` (restore tooling).

Which `infra.yaml` keys each part reads is the last table in `docs/infra-reference.md`. Nothing here reads `global-values.yaml` anchors any more.

## Commands

All through `deploy/provision_infra.sh`: `aws [plan|apply|destroy]` (no action = backend if missing, all parts, default StorageClass), `aws <part> [plan|apply|destroy]`, `aws backend`, `aws default_sc`, `aws grant_admin`. `AUTO_APPROVE=1` skips prompts on a single part. Unless the action is `backend`/`default_sc`/`grant_admin`, it needs `secrets.yaml` (run `generate_secrets.sh` first) when `database.enabled` is not `false`.

`aws destroy` (and `aws eks destroy`) first deletes the cluster's LoadBalancer Services — Kubernetes-made ELBs that tofu does not track and that would block the network destroy. It prompts, and fails if the cluster is unreachable (private endpoint: connect the VPN first).

## Provision order

Terragrunt orders units from their `dependency` blocks:

- `network` and `storage` have no dependencies.
- `eks` ← `network`.
- `iam` ← `eks` (OIDC provider) + `storage` (bucket ARNs).
- `rds` ← `network` + `eks` (cluster SG is the only source allowed on 5432).
- `backup` ← `eks` only.
- `pritunl` ← `network`; `bastion` ← `network` + `eks`.
- `output-file` ← `iam` + `storage` + `rds`.

`bastion`, `pritunl`, `rds` and `backup` carry an `exclude` block, so `run --all` skips them when `bastion.enabled` / `vpn.enabled` / `database.enabled` is `false`, or when `backup.enabled` is not `true` (backup defaults off when the key is missing; the others default on). Running a part by name (`aws bastion apply`) ignores these flags.

`_common/*.hcl` give each dependency `mock_outputs` so `plan` works before upstream state exists. `_common/eks.hcl`'s `network` mock must carry real-shaped `subnets` entries (one per `subnet_config` key), not an empty map: `cluster.node_subnets` indexes that map, and on a brand-new instance's first `run --all apply`, `network` has no state, so an empty mock fails every such apply with `Invalid index` before `network` runs.

## Network topology (`network`)

VPC with **public** and **private** subnets. Public subnets host the IGW and, when `network.nat_gateway` is true, one NAT gateway per AZ. Private subnets are `private-eks-*` (node subnets, exposed as `private_eks_subnet_ids`, auto-selected by `eks`) plus small `/28` RDS subnets. `pritunl` lands in the first public subnet, `bastion` in the first `private-eks-*` subnet. `network.create: false` with a `vpc_id` **joins** a shared VPC: the cluster creates only its own private subnets (`subnet_config`), route tables and security group in it, routes through the VPC's existing NAT gateways, and tags the shared public subnets with its cluster tag (`aws_ec2_tag`). In that mode `private_subnet_ids` and `private_eks_subnet_ids` are this cluster's own subnets only, never every private subnet in the VPC, so `rds` and `eks` cannot pick up another cluster's. The shared VPC itself is a `create: true` instance run with `provision_infra.sh aws shared_vpc` (network, then pritunl).

## EKS (`eks`)

The node group and the `vpc-cni`, `coredns`, `kube-proxy` and EBS CSI add-ons follow `cluster.version`. Upgrade one minor at a time.

`aws.node_capacity_type` (`ON_DEMAND`/`SPOT`): **changing it on a live node group forces replacement**, as does `aws.node_instance_type`. Nodes run in `private-eks-*` subnets unless `cluster.node_subnets` pins them. **EBS is AZ-locked**, so a single-node cluster must stay in one AZ.

The module encrypts **Kubernetes Secrets at rest** with a customer-managed KMS key (`aws_kms_key.eks_secrets`, rotation on) in `encryption_config`; the cluster role gets an inline KMS policy. Enabling it is **one-way** in EKS, and on a live cluster an in-place update. `authentication_mode = API_AND_CONFIG_MAP` is required by the bastion access entry and by `backup`.

### Control-plane log retention

When `aws.cloudwatch.enabled` is true, EKS auto-creates `/aws/eks/<cluster>/cluster` with **no retention** unless it exists first, so the module declares the group (`aws_cloudwatch_log_group.eks`, `aws.cloudwatch.log_retention_days`, `0` = never expire) and the cluster `depends_on` it. If EKS already auto-created it, the first apply fails with "log group already exists"; import once, then apply:

```bash
cd infra/aws/units/eks   # with INSTANCE_DIR exported and tf.sh sourced
terragrunt import aws_cloudwatch_log_group.eks '/aws/eks/<name>-<environment>-cluster/cluster'
```

## Managed Postgres (`rds`) and the `database.enabled` switch

`rds` is on by default; **`database.enabled: false`** skips the unit entirely (and `output-file` then writes no Postgres host), after which `postgresql.enabled: true` in `common-services-overrides.yaml` gives in-cluster Postgres. The admin password is read from `secrets.yaml` (`global.secrets.postgres.adminPassword`) at plan time, so `generate_secrets.sh` must run before the first apply. Its SG allows `5432` only from the EKS cluster SG. `database.subnet_keys` (default empty = every private subnet) builds the DB subnet group from named `subnet_config` keys instead; set it only on a new database, since changing it on a live one fails while the instance sits in a removed subnet. `database.deletion_protection` defaults `true`, so set it `false` on throwaway instances or destroy fails.

**Pointing the charts at RDS is automated.** The `rds` `db_address` flows via `_common/output-file.hcl` → `postgres_host` into `output-file`, which — **only when non-empty** — writes `global.cloud.postgres.host` into `cloud-values.yaml`; the same file always carries `global.database.host` for campaign-manager (RDS host if set, else the in-cluster service). Charts layer `cloud-values.yaml` after `global-values.yaml`, so RDS overrides the in-cluster default; the host also switches on the common-services bootstrap Job, which creates the app roles/databases/extensions on RDS. With no RDS the key is omitted and the in-cluster default stands. In `output-file`'s mock, `db_address` is the in-cluster service name, so a plan against empty state never renders a dummy host.

## `output-file` — fills in `cloud-values.yaml`

It sets only these keys in `$INSTANCE_DIR/cloud-values.yaml` (gitignored): S3 region/bucket, the app IRSA role ARN, the RDS host above, and the signals hosts/origins/network computed from `global-values.yaml` (`signals_public_hosts` is the sole source of served hostnames). The file is yours: comments and other keys (e.g. `forcePathStyle`) stay as they are, it is copied from `deploy/template/` when missing, and `destroy` never deletes it. The patching is `set-yaml-values.py` run by a `terraform_data` resource (needs `python3`); a failed run is retried on the next apply. Secrets are **not** written here any more; the module's `removed` blocks drop the old resources from state without deleting files. After changing anything that feeds it (hosts, bucket, database), run `bash provision_infra.sh aws output-file apply` and redeploy the affected releases. `deploy_services.sh` fails fast if `cloud-values.yaml` is missing.

## Secrets

All secrets live in one plaintext, gitignored `$INSTANCE_DIR/secrets.yaml`. `deploy/generate_secrets.sh` fills the empty generated ones with openssl and never replaces a set value; the `UPDATE_THIS_VALUE` ones are entered by hand (leave them for features not in use). The key list and what each feeds is in `deploy/template/secrets.yaml` and `docs/services-reference.md`. Gotchas:

- The **service api keys** (`apiKeys.signalstackAdmin`, `signalsSearch`, `rayaVoiceBot`) are raw `x-api-key` values, generated 48 characters; the signals migrate-job's `provision_service_users.sql` rejects anything shorter than 32. Only their hash is stored; see `helm/CLAUDE.md` → *Service apikeys*. Do not conflate them with the `keycloak.*ClientSecret` family (Keycloak client secrets); `apiKeys.rayaVoiceBot` and `keycloak.voiceDpgSignalsSecret` belong to the same voice bot on purpose and must stay separately rotatable. `raya.apiKey` is the separate **outbound** key.
- Google API keys accept one application restriction, and referrer restrictions are per-origin, so there is one browser key per app (`signals.googleMapsApiKey`, `aggregator.googleMapsApiKey`) plus a server key (`signals.googleGeocodingApiKey`, restricted to the NAT gateway EIPs). The browser keys need **Maps JavaScript API and Places API (New)** both; the loader script is blocked by a Places-only restriction.
- Discord webhook placeholders stay **URL-shaped** — Alertmanager validates `webhook_url` at config load, so a bare placeholder bricks the alertmanager config when discord is enabled.
- `msg91.templateId` renders `""` when left as `UPDATE_THIS_VALUE`: notification-service publishes its `login_otp` row from it on first boot and never re-reads it, so set it before the first notification-service deploy.
- The `.gitignore` entry is path-scoped (`deploy/**/secrets.yaml`): a bare `secrets.yaml` pattern would also swallow the charts' committed `templates/secrets.yaml`.

## Storage (`storage`) and the app bucket

The aggregator api/worker write to one S3 bucket through one IRSA role, `app_sa` (created by `iam`). The bucket is `storage.buckets.<key>`, selected by `storage.app_bucket_key` (default `public`); default entry `public: {type: private}` blocks all public access since it holds participant data (bulk-upload CSVs, campaign exports) and the aggregator only hands out signed links. Keep the key `public` so existing instances keep their `-public` bucket instead of planning a destroy.

- Three things are easy to conflate: the map **key** is the bucket name suffix (`<name>-<environment>-<account>-<key>`), **`type`** is the access control, **`app_bucket_key`** picks which entry becomes `global.s3.bucket` and the `app_sa` policy ARN.
- **`app_bucket_key` must name a real entry**; the `storage` outputs carry a `precondition` that fails the plan naming the available keys. Without it the key would resolve to `""`, an empty `global.s3.bucket` that no chart guards: the aggregator installs green and the first bulk upload fails at runtime.
- **Removing a bucket entry plans a destroy and the module sets no `force_destroy`**, so apply fails with `BucketNotEmpty` while any object remains. Copy out and empty it first.

### Lifecycle rules — one config, three rules, the prefixes are load-bearing

S3 allows exactly **one** lifecycle configuration per bucket; all rules live in `aws_s3_bucket_lifecycle_configuration.this`, and a second resource on the same bucket would overwrite it.

- **`campaign-export-expiry`** deletes `campaign_export_prefix` (default `campaign-exports/`) after `global.campaignExportExpiryDays` (`global-values.yaml`). The same knob sets the aggregator's `EXPORT_URL_TTL_SECONDS` (`× 86400`, `helm/aggregator/templates/configmap-global.yaml`, read by the worker), so file and link expiry cannot drift.
- **`bulk-upload-expiry`** deletes `bulk_upload_prefix` (default `bulk-uploads/`) after `storage.bulk_upload_retention_days` (30); noncurrent versions after 1 day.
- **`abort-incomplete-multipart-upload`** is deliberately bucket-wide (`storage.abort_incomplete_multipart_days`, 7): it can only remove unreachable parts.
- **The prefix scoping is the whole safety story.** The bucket is shared with `<network>/` app files that must never expire. Both prefix variables reject an empty string (`filter { prefix = "" }` is legal and means the entire bucket). Prefixes must match the code that writes the keys (`campaign-exports/<signalstackOrgId>/<jobId>.csv` in aggregator-dpg `apps/worker`; `bulk-uploads/<aggregatorId>/<uploadId>/{raw,errors}.csv` in the aggregator API). **A prefix that matches nothing fails silently** — objects just never expire.
- `noncurrent_version_expiration` is unconditional (not gated on versioning): the worker writes a deterministic per-job key, so a retry on a versioned bucket would leave a noncurrent copy of the PII.
- Any knob at `0` drops its rule; all `0` skips the resource (S3 rejects an empty config).

Verify without waiting a day: S3 returns the computed delete date as `x-amz-expiration`.

```bash
aws s3api put-object --bucket <bucket> --key campaign-exports/_probe/probe.csv --body /tmp/probe.csv
aws s3api head-object --bucket <bucket> --key campaign-exports/_probe/probe.csv --query Expiration  # rule-id="campaign-export-expiry"
aws s3api head-object --bucket <bucket> --key <network>/<any> --query Expiration                    # None (negative control)
aws s3api delete-object --bucket <bucket> --key campaign-exports/_probe/probe.csv
```

Repeat with `bulk-uploads/_probe/probe.csv` (rule-id `bulk-upload-expiry`). Always run the negative control, and each probe must name its own rule-id; a swap means a prefix is wrong. **The file always outlives the link**: S3 rounds expiry up to the next UTC midnight (a 1-day rule on an 11:00 object expires ~37h later), so `campaignExportExpiryDays` is a retention floor and the export email must not claim instant deletion (copy lives in aggregator-dpg).

## Cluster backup (`backup`) — agent-free, whole-cluster, EBS-CSI-only

AWS Backup for EKS, not Velero: no Helm release, no CRDs, no in-cluster agent; it calls the EKS API directly, hence `API_AND_CONFIG_MAP` on `eks`. Gated by `backup.enabled` (template ships `true`, prod schedule/retention; dev/UAT override both). `backup.schedule` and `backup.retention_days` have **no default**; with `enabled: true` and either missing, the plan `precondition` fails loudly.

**Only PVs on the EBS/EFS/S3 CSI driver are backed up, not the in-tree `kubernetes.io/aws-ebs` plugin.** An in-tree PV still reports a "successful" backup — cluster state only, data silently missing. Check `kubectl get pv -o custom-columns=...DRIVER:.spec.csi.driver` before enabling.

Two IAM roles, deliberately: `eks_backup` (on the plan/selection, backup-only, runs unattended) and `eks_restore` (`AWSBackupServiceRolePolicyForRestores` only, **never** referenced by the plan, so nothing automated can pass it). Both trust only `backup.amazonaws.com`; a restore happens when a human calls `start-restore-job --iam-role-arn` and AWS Backup assumes the role, gated by account-level IAM (`backup:StartRestoreJob` + `iam:PassRole`). **The module assumes that gate exists as an external precondition** and ships no policy for it. `AWSBackupFullAccessPolicyForRestore` is not attached anywhere: it is an EKS *cluster access policy* (`arn:aws:eks::aws:cluster-access-policy/...`), not an IAM managed policy (the IAM ARN 404s), and AWS Backup creates the access entries it needs during the restore.

**Vault lock and destroy.** The lock runs in **governance mode**: `aws_backup_vault_lock_configuration` deliberately omits `changeable_for_days`; setting it (any value) switches to compliance mode, irreversible after a 72-hour cooling-off. `backup.min_retention_days`/`max_retention_days` are the lock's floor/ceiling, and `retention_days` must sit between them (`precondition`). `backup.vault_lock: false` creates the vault without the lock (throwaway instances; destroy then needs no lock-removal permission); a locked vault can only be removed by a principal allowed `backup:DeleteBackupVaultLockConfiguration`. `backup.force_destroy` (default `false`; `true` for throwaway instances) makes destroying the unit delete its recovery points; a lock still blocks deleting points inside the retention window.

Does **not** cover prod Postgres — RDS has its own `database.backup_days`; an RDS-backed cluster has no Postgres PVC to see. In-cluster Postgres is covered automatically, but a snapshot of a live volume is crash-consistent, not WAL-aware.

**`infra/aws/scripts/aws-backup/`** — operator tooling for on-demand backup, listing recovery points, restore (full or namespace-scoped, same or different cluster), job status, verification. Scripts read `$INSTANCE_DIR/infra.yaml` and derive vault/role/cluster names from it. Read its `README.md` before a first restore.

## Private-cluster access (`pritunl` + `bastion`, `vpn.enabled` / `bastion.enabled` default `true`)

- **`pritunl`** — Pritunl OpenVPN server (Ubuntu 22.04 + MongoDB via cloud-init) in a **public** subnet with an Elastic IP; the one front door routing the VPC CIDR to connected laptops. Its SG splits two surfaces. **OpenVPN 1194 UDP+TCP** takes `vpn.ingress_cidrs`, default `0.0.0.0/0` and **deliberately open**: every connection is authenticated by a per-user client certificate, so a source-IP gate buys nothing and locks out users whose ISP lease moves. **SSH 22 + web-admin 443** take `vpn.admin_ingress_cidrs`, and the module always appends the VPC CIDR, so admin is reachable only on the private IP to anyone already on the VPN; a public CIDR there is only for the one-time bootstrap. `t3.small` minimum (MongoDB RAM). `lifecycle.ignore_changes` on `associate_public_ip_address` and `ami` so day-2 edits don't recreate it — recreation would wipe the hand-configured Pritunl org/user/server (set up once by hand over SSH).
- **`bastion`** — Amazon-Linux-2023 deploy workstation in a **private** `private-eks-*` subnet, **no public IP**, SSH from the VPC CIDR only (reachable after VPN connect). Ships kubectl/helm/aws-cli/k9s/git/yq, pre-runs `aws eks update-kubeconfig`, and is mapped into the cluster with `AmazonEKSClusterAdminPolicy` via an EKS access entry. No repo code baked in: `git pull` and deploy from here. `t3.medium` default; smaller runs out of memory on `helm template`.

Access is **SSH public key only** (`bastion.authorized_keys`, also used by the VPN host unless `vpn.authorized_keys` is set; no secret lands in tfstate). Keys are written at first boot only (the hosts ignore later start-up script changes, so an apply never restarts them); edit `authorized_keys` on the host by hand to change them. A CIDR change in `infra.yaml` re-applies normally. To go fully private-endpoint: set `cluster.public_endpoint` and `cluster.private_endpoint` both `true`, verify from the bastion, then set public to `false`.

### Granting a human cluster-admin — `provision_infra.sh aws grant_admin`

The bastion's access entry is Terraform (`modules/bastion/main.tf`) because its principal is a role Terraform creates. A **human's** principal changes with whoever runs the apply, and encoding "the caller" in state means the next engineer's apply revokes the previous one's access. So that half is a standalone script (`infra/aws/scripts/grant-cluster-admin.sh`), run via `provision_infra.sh` with `INSTANCE_DIR` exported:

```bash
bash provision_infra.sh aws grant_admin                     # grant whoever is running it
bash provision_infra.sh aws grant_admin <principal-arn>     # grant someone else
bash provision_infra.sh aws grant_admin --list              # existing entries
bash provision_infra.sh aws grant_admin --dry-run           # preview (works before the cluster exists)
```

**The ARN conversion is the point.** `aws sts get-caller-identity` returns an STS *session* ARN (`arn:aws:sts::<acct>:assumed-role/AWSReservedSSO_DevOpsEngineer_<suffix>/you@example.com`); access entries take an IAM *role* ARN, so the session name goes.

**Keep the path.** `CreateAccessEntry` validates `principalArn` against IAM, so a hand-built pathless ARN names a role that does not exist and fails with `InvalidParameterException: The specified principalArn is invalid`. SSO roles live at `/aws-reserved/sso.amazonaws.com/<region>/<RoleName>`. Stripping the path is the rule for the **aws-auth ConfigMap** — the opposite API.

The script resolves the bare role name through `aws iam get-role` (the region segment is the Identity Center instance's, not the cluster's) and, if `iam:GetRole` is denied, fails with the console lookup to run rather than guessing. It is idempotent on both halves (`ResourceInUseException` is success; the policy association is an upsert). The association is the half that grants anything — an entry with no policy authenticates and authorises nothing.

Cluster name resolves as `CLUSTER_NAME` → the kubeconfig context (an EKS cluster ARN, so name *and* region) → `<name>-<environment>-cluster` from `infra.yaml`. Region: `AWS_REGION` → the context ARN → `infra.yaml` `region`.

## IAM permissions boundary (every role must carry it)

Every `aws_iam_role` this repo creates sets `permissions_boundary` from **`aws.permissions_boundary_policy_name`** in `infra.yaml` — a policy **name**, not an ARN. Each module composes the ARN from the current partition and account id, so one name works in every account and **no account id is hard-coded**.

**Empty is valid.** The module var defaults to `""`, the local resolves to `null`, and the argument is omitted, so the modules work unchanged in an account with no boundary requirement. `deploy/template/infra.yaml` ships `""`; set the account's real policy name where one is required.

**Distinguish the failure modes.** A *wrong* name gives `NoSuchEntity` (the account baseline was never applied). An *empty* value in an account that requires a boundary gives `no identity-based policy allows the iam:CreateRole action`, which reads like a missing permission but is an unmatched condition; "with an explicit deny in an identity-based policy" is a Deny statement firing. Do not chase it as a permissions request to the account admin.

> **EXISTING INSTANCES MUST HAVE THE KEY.** An `infra.yaml` with no `aws.permissions_boundary_policy_name` attaches none, and the next role creation fails with the `iam:CreateRole` error above. `_common/*.hcl` reads it with `try(..., null)`, not `""`, so **null** = key absent (a mistake) and **`""`** = a deliberate choice. Both attach nothing, so each module carries a `check "permissions_boundary_configured"` that **warns** on null and stays silent on `""` — a warning, not an error, so the no-boundary account keeps working.

The `DevOpsEngineer` Identity Center permission set grants `iam:CreateRole`, `PutRolePolicy`, `AttachRolePolicy`, `DeleteRole`, `UpdateAssumeRolePolicy`, `PassRole` and `PutRolePermissionsBoundary` **only when the request carries that boundary**. The boundary is **deny-only** (allows `*`, denies the privilege-escalation set), so a role needing a new AWS service never needs it amended, and it is **never created or modified by a deploy**.

Baselining a new account is a separate, admin-only step: **`scripts/create-permissions-boundary.sh --name <YourWorkloadBoundary>`** with the document in `scripts/permissions-boundary.json`. `--name` has no default on purpose. It is **create-only**: against an existing policy it reports and exits, since publishing a new default version silently re-caps every attached role. `--verify` diffs live against the committed document; `--update` publishes a new version deliberately. The LIVE policy is authoritative when they differ.

Roles inside third-party modules take it through their own variable: both `iam-role-for-service-accounts-eks` instances in `eks` use `role_permissions_boundary_arn`. When adding any new role, set the boundary in the same commit; a miss only surfaces at apply time. **Backfilling existing roles** is an in-place update (`~`, never `-/+`); if a role plans as a *replacement*, stop — replacing a live EKS cluster role takes the cluster down.

## Infra state

tfstate lives in an S3 bucket `<name>-<environment>-<account>-tfstate` (encrypted, versioned, private) created by `provision_infra.sh aws backend` (`create_tf_backend.sh`, which also writes the instance's `tf.sh` exporting `TERRAFORM_BACKEND_BUCKET` and `AWS_REGION`; other commands source it). State is never committed; `.terragrunt-cache/`, `*.tfstate`, `tf.sh`, `cloud-values.yaml` and `secrets.yaml` are gitignored (apply fills cloud-values.yaml in place).

The backend uses **`use_lockfile = true`** (`units/root.hcl`): OpenTofu's native S3 conditional-write lock, so concurrent applies can't corrupt state. No DynamoDB table is needed or created.

## Azure (`infra/azure/`)

Same layout as `infra/aws/` (`units/`, `_common/`, `modules/`, `scripts/`), run with `provision_infra.sh azure ...`, which also requires `cloud: azure` in `infra.yaml` (absent = `aws`). The same `infra.yaml` template serves both clouds: shared sections at the top, Azure-only keys and the subnet layout under `azure:` (`azure.subnet_config`); `_common/locals.hcl` holds the shared names (resource group defaults to `<name>-<environment>-rg`). Units: `network aks storage identity postgres backup bastion pritunl output-file` (aliases `cluster`=aks, `database`=postgres, `vpn`=pritunl).

- **Order:** `network` first (it owns the resource group); `aks`, `storage`, `postgres`, `pritunl` ← `network`; `identity` ← `aks` (OIDC issuer) + `storage`; `backup`, `bastion` ← `aks`; `output-file` ← `identity` + `storage` + `postgres`.
- **State:** `scripts/create_tf_backend.sh` creates `<name>-<environment>-tfstate-rg` and a storage account with shared keys off, gives the caller Storage Blob Data Contributor, and writes `tf.sh` (`ARM_SUBSCRIPTION_ID`, `TF_BACKEND_RESOURCE_GROUP`, `TF_BACKEND_STORAGE_ACCOUNT`). The backend and provider use Entra ID auth (`use_azuread_auth`, `storage_use_azuread`), so the app storage account can keep shared keys off too.
- **AKS:** Entra ID with Azure RBAC and local accounts off, so kubectl needs `kubelogin` and a role from `grant_admin` (`AKS RBAC Cluster Admin`). Azure CNI overlay with Cilium; pods take `pod_cidr`, so the `aks` subnet sizes for nodes only. Secrets are encrypted with a Key Vault key (purge protection on, so a destroyed vault blocks its name for 90 days). Raising `cluster.version` upgrades the control plane and then the default node pool (`orchestrator_version` follows it); AKS allows one minor version per step. `cluster.public_endpoint` is fixed once the cluster exists: Azure replaces the cluster when it changes, so the `aks` unit fails the plan. `cluster.public_endpoint: false` makes a private cluster; it also gets a public DNS name that resolves to the private IP, so `az aks get-credentials --public-fqdn` works from a laptop on the VPN (the private name resolves only inside the VNet, where the bastion uses it).
- **App identity (IRSA equivalent):** `identity` creates a user-assigned identity with federated credentials for `azure.service_account_subjects`, Storage Blob Data Contributor on the app container and Delegator on the account (user-delegation SAS). The charts pick it up from `global.cloud.azure.workloadIdentity.clientId` (service-account annotation plus the `azure.workload.identity/use` pod label).
- **Postgres:** Flexible Server in a delegated subnet with a private DNS zone; extensions are allow-listed through `azure.extensions`. New databases give `public` to `azure_pg_admin`, so `output-file` sets `postgresBootstrap.grantPublicSchema` and `global.cloud.postgres.adminUser`. A CanNotDelete lock stands in for deletion protection; it sits in the same state as the server, so `provision_infra.sh` refuses `destroy` (all parts or `postgres`) while `database.deletion_protection` is not `false`. The admin password needs 3 of 4 character classes: `generate_secrets.sh` makes it `mixed` (upper, lower, digits), and the module rejects a weaker one at plan; an instance with an older hex password has to empty it and re-run the generator before the first Azure apply.
- **output-file:** reuses `infra/aws/modules/output-file/set-yaml-values.py`. Besides the signals and database keys it empties the S3 keys, removes `global.cloud.iam`, and writes the Kong overrides for the Azure load balancer (no PROXY protocol: `externalTrafficPolicy: Local`, `real_ip_header: X-Forwarded-For`, trusted IPs = VNet CIDR) plus `metrics-server.enabled: false` and `clusterAutoscaler.enabled: false` (AKS runs both).
- **Backup:** Azure Backup for AKS (vault, cluster extension, trusted access, snapshot resource group). `backup.schedule` is ISO 8601; retention is in the operational store only. The snapshot resource group blocks the unit's destroy while it still holds snapshots.
- **Ordering and retries:** role assignments take a minute to reach Key Vault and ARM, so `aks` and `backup` wait 90s (`time_sleep.rbac`) before the resources that use them. `identity` applies with `-parallelism=1` because Azure rejects concurrent federated-credential writes on one identity. The bastion fetches its kubeconfig through a systemd unit that retries every 30s until its roles exist. SSH keys (`bastion.authorized_keys`) are written to the running bastion and VPN host by a VM run command, because changing a VM's `admin_ssh_key` would replace the VM; adding or removing a key and re-applying `bastion`/`pritunl` updates `authorized_keys` in place.
- **Egress:** the cluster uses the NAT gateway only when `network` created it (`network.create` and `network.nat_gateway`); an existing VNet egresses through the load balancer, and the bastion then has no outbound access unless that VNet provides one.
- **Monitoring:** `azure.monitor.enabled` adds Log Analytics, Container Insights with MSI auth and the data collection rule it needs. The Key Vault KMS key rotates yearly and never expires.
- **Guards:** `provision_infra.sh` needs the cloud as its first argument and refuses one that differs from `infra.yaml`'s `cloud:` and an Azure `infra.yaml` with no `azure.subscription_id`; the modules reject an `infra.yaml` with no `aks` subnet, HA on a Burstable SKU, bucket keys that are not valid container names, placeholder SSH keys and a missing VM subnet. `database.force_ssl` defaults to `false` as on AWS; set it `true` where the apps support TLS.
- **Not covered:** the aggregator and s3-export only speak S3, so Blob needs app support first; SES has no Azure equivalent (use SMTP). Nothing here has been applied against a real subscription yet.
