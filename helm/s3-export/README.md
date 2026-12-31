# s3-export

Umbrella Helm chart for a CronJob that dumps Signals data (users, items, item actions), the aggregator organisation list and the registration links to S3. It uses the `adhoc-scripts/signals-s3-export` image and writes gzipped NDJSON. The aggregator's `GET /v1/campaign/dump` hands out signed links to these files.

It deploys release `s3-export` into namespace `s3-export`. It is not part of `deploy_all_services`; run it on its own. The one subchart, `s3-export` under `charts/`, is off until `s3-export.enabled: true`.

Each run overwrites one object per table:

```
s3://<global.s3.bucket>/[<s3.prefix>/]<network>/<instance id>/user.ndjson.gz
                                                              items.ndjson.gz
                                                              item_actions.ndjson.gz
                                                              aggregators.ndjson.gz
                                                              registration_links.ndjson.gz
```

## Before you configure

- `common-services` is deployed, and `deploy_common_services` was re-run after the Signals and aggregator databases existed. That run gives the read-only roles `campaign_manager_signals_ro` (Signals) and `aggregator_export_ro` (aggregator) their grants.
- The aggregator database has migration 0032 or later. The export reads `organisations` with its `parent_id`, `depth` and `known_as` columns. On an older aggregator the grant is skipped and every run fails validation and writes nothing.
- The organisation id conversion has run, and `deploy_common_services` was run after it. The manifests in this chart list the new organisation and coordinator id columns, so they also need an export image that has them. Without either, every run fails validation and writes nothing. Follow the [release order](../common-services/README.md#moving-the-exports-to-the-new-organisation-and-coordinator-ids).
- The aggregator release serves `GET /v1/campaign/dump`. Without it the files are written but nothing hands them out.
- `keycloak` is deployed. The dump route accepts only a token from the `campaign-manager` client's service account.
- The export image is built from adhoc-scripts#31 or later (it reads the `organisations`, `users`, `contact` and `registration_links` tables). An older image fails validation and writes nothing, Signals included.
- The infra step has run, so the app bucket and IAM role exist, and `system:serviceaccount:s3-export:signals-s3-export` is listed in `service_account_subjects` in `infra.yaml`. Re-run `bash provision_infra.sh aws` after adding it.
- `<instance>/s3-export-overrides.yaml` exists (copy it from `deploy/template/`; the deploy stops without it).
- The image is private by default. Set `ghcr_username` / `ghcr_pat` in `secrets.yaml`. The deploy script creates the `ghcr-pull` secret in the `s3-export` namespace.
- Never run an older exporter inside the Signals chart against the same bucket keys at the same time.

## How to configure

Do not edit the chart's `values.yaml` or the subchart `values.yaml`. Set values in the instance folder, then run from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_s3_exporter
```

The release is installed with these files, in this order (later wins):

1. `global-images.yaml`
2. `global-values.yaml`
3. `s3-export-overrides.yaml`
4. `cloud-values.yaml`
5. `secrets.yaml`
6. `EXTRA_HELM_ARGS`

`global-resources.yaml` is not layered for this release. Set `s3-export.resources` in `s3-export-overrides.yaml` if the defaults do not fit.

To run it once without waiting for the schedule:

```bash
kubectl -n s3-export create job s3-export-manual --from=cronjob/s3-export-<instance-id>
kubectl -n s3-export logs -f job/s3-export-manual
```

The CronJob name uses the instance id with `_` turned into `-`.

## Values to fill in

### Shared (`global`)

| Key | Where to set it | What it is |
|---|---|---|
| `global.s3.bucket`, `.region` | `cloud-values.yaml` | The app bucket. Written by the infra step. The render fails if the bucket is empty. |
| `global.cloud.iam.appRoleArn` | `cloud-values.yaml` | IAM role the service account assumes (AWS). The render fails if the key is present and empty; leave the key out off AWS and use the access keys below. |
| `global.database.host`, `.port` | `cloud-values.yaml` | Postgres host. Used to build the two database URLs. |
| `global.publicHost` | `global-values.yaml` | Base of the registration link URLs when `s3-export.export.publicLinkBaseUrl` is empty. |
| `global.secrets.postgres.campaignManagerSignalsRoPassword` | `secrets.yaml` | Password of the Signals read-only login. |
| `global.secrets.postgres.aggregatorExportRoPassword` | `secrets.yaml` | Password of the aggregator read-only login. |

### `s3-export`

| Key | Where to set it | What it is | Default |
|---|---|---|---|
| `s3-export.enabled` | `s3-export-overrides.yaml` | Off renders nothing. | `false` |
| `s3-export.instances[].id` | `global-values.yaml` (`_campaign_manager_instance_id`) | Instance id. One CronJob per entry. Never change it once set. | none |
| `s3-export.instances[].network` | `global-values.yaml` (`_network`) | Network to export. Needs `charts/s3-export/files/manifests/<network>.json` (`blue_dot` and `purple_dot` ship). | none |
| `s3-export.instances[].schedule` | `global-values.yaml` | Cron expression, in `cronJob.timeZone`. Set `suspend: true` on an instance to pause it. | `0 0,12 * * *` (template) |
| `s3-export.image.tag` | `global-images.yaml` | Exporter image tag. Required. | `""` (template: `sha-5888d4c`) |
| `s3-export.imagePullSecret.private` | `global-images.yaml` | `true` if the image is private. | `false` (template: `true`) |
| `s3-export.s3.endpointUrl`, `.forcePathStyle` | `s3-export-overrides.yaml` | S3-compatible endpoint (for example MinIO) and path-style addressing. Empty uses AWS S3. | `""`, `false` |
| `s3-export.s3.credentials.accessKeyId`, `.secretAccessKey` | `secrets.yaml` | Static access keys for a cluster with no IAM role (MinIO). Leave empty on AWS; when set they replace the role. | `""` |
| `s3-export.s3.existingCredentialsSecret` | `s3-export-overrides.yaml` | Name of a Secret you created with `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. Wins over the keys above. | `""` |
| `s3-export.s3.prefix` | `s3-export-overrides.yaml` | Folder under the bucket. Must match `global.campaignDumpPrefix`. | `""` |
| `s3-export.export.publicLinkBaseUrl` | `s3-export-overrides.yaml` | Base of `registration_url`. Empty uses `https://<global.publicHost>`. The run stops if neither is set. | `""` |
| `s3-export.cronJob.timeZone` | `s3-export-overrides.yaml` | Time zone of the schedule. | `Asia/Kolkata` |
| `s3-export.serviceAccount.name` | `s3-export-overrides.yaml` | Service account name. Must match the subject in `infra.yaml`. | `signals-s3-export` |

The two database URLs are built from the passwords and `global.database.host`: `postgresql://campaign_manager_signals_ro@.../dpg` and `postgresql://aggregator_export_ro@.../aggregator`. To supply them yourself, set `s3-export.databaseUrl` and `s3-export.aggDatabaseUrl`, or point `s3-export.existingSecret` at a Secret carrying `DATABASE_URL` and `AGG_DATABASE_URL`.

### Aggregator side

The aggregator reads the files with its own `app_sa` role, so it needs no new permission. In `global-values.yaml`, `global.campaignDumpInstanceId` follows the same instance id automatically. Set `global.campaignDumpPrefix` to the same value as `s3-export.s3.prefix`. The tables it serves are `aggregator-api.campaignDumpFiles` (or `global.campaignDumpFiles`, which wins); each must be in the export manifest.

The exporter writes with the same `app_sa` role, which has full read, write and delete access to the app bucket. That is wider than it needs to be.

## Remove

```bash
helm uninstall s3-export -n s3-export
kubectl -n s3-export delete secret ghcr-pull
```

The objects already in S3 stay until they are deleted.
