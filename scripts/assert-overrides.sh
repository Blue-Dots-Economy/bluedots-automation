#!/usr/bin/env bash
# Renders each chart with the template's overrides files and checks the settings they own reach the manifests.
set -euo pipefail
cd "$(dirname "$0")/.."
T=deploy/template; [[ -d $T ]] || T=opentofu/aws/template
R=helm/global-resources.yaml; [[ -f $R ]] || R=$T/global-resources.yaml
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "::error::overrides: $*"; exit 1; }
base=(-f "$R" -f "$T/global-images.yaml" -f "$T/global-values.yaml")
on() { sed 's/enabled: false/enabled: true/' "$T/$1-overrides.yaml" > "$tmp/$1-on.yaml"; }

for f in "$T"/*-overrides.yaml; do python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$f" || fail "$f is not valid YAML"; done

helm template m helm/monitoring -f "$T/global-values.yaml" -f "$T/monitoring-overrides.yaml" > "$tmp/mon.yaml"
n=$(grep -c 'storageClass\(Name\)\?: gp3' "$tmp/mon.yaml" || true)
[[ $n -ge 4 ]] || fail "monitoring renders $n storage-class pins, expected 4 (grafana, prometheus, alertmanager, loki)"

pg_render() { helm template cs helm/common-services "${base[@]}" -f "$1" --set postgres.host=h.invalid --set credentials.postgresAdminPassword=x --set credentials.notificationPassword=x | grep -c 'Source: platform/charts/postgresql' || true; }
pg=$(python3 -c 'import sys,yaml; print(str(yaml.safe_load(open(sys.argv[1]))["postgresql"]["enabled"]).lower())' "$T/common-services-overrides.yaml")
flip=true; [[ $pg == true ]] && flip=false
printf 'postgresql:\n  enabled: %s\n' "$flip" > "$tmp/cs-flip.yaml"
n_file=$(pg_render "$T/common-services-overrides.yaml"); n_flip=$(pg_render "$tmp/cs-flip.yaml")
if [[ $pg == true ]]; then
  [[ $n_file -gt 0 && $n_flip -eq 0 ]] || fail "postgresql.enabled does not switch in-cluster Postgres (on=$n_file off=$n_flip)"
else
  [[ $n_file -eq 0 && $n_flip -gt 0 ]] || fail "postgresql.enabled does not switch in-cluster Postgres (as shipped=$n_file flipped=$n_flip)"
fi

helm template cm helm/campaign-manager "${base[@]}" -f "$T/campaign-manager-overrides.yaml" > "$tmp/cm-off.yaml"
! grep -q '^kind:' "$tmp/cm-off.yaml" || fail "campaign-manager renders objects while switched off"
on campaign-manager
helm template cm helm/campaign-manager "${base[@]}" -f "$tmp/campaign-manager-on.yaml" --set app.image.tag=x --set raya-sync.image.tag=x --set platform-sync.image.tag=x \
  --set global.database.host=h --set global.database.password=p --set app.database.admin.password=p > "$tmp/cm-on.yaml"
for k in Deployment Ingress CronJob; do grep -q "^kind: $k" "$tmp/cm-on.yaml" || fail "campaign-manager switched on does not render a $k"; done
grep -q 'campaign-manager.domain.com' "$tmp/cm-on.yaml" || fail "campaign-manager ingress host from the overrides is not rendered"

helm template s3 helm/s3-export -f "$T/global-images.yaml" -f "$T/global-values.yaml" -f "$T/s3-export-overrides.yaml" > "$tmp/s3-off.yaml"
! grep -q '^kind:' "$tmp/s3-off.yaml" || fail "s3-export renders objects while switched off"
on s3-export
helm template s3 helm/s3-export -f "$T/global-images.yaml" -f "$T/global-values.yaml" -f "$tmp/s3-export-on.yaml" --set 's3-export.instances[0].id=x' \
  --set global.s3.bucket=b --set s3-export.databaseUrl=postgresql://x --set s3-export.aggDatabaseUrl=postgresql://x > "$tmp/s3-on.yaml"
grep -q '^kind: CronJob' "$tmp/s3-on.yaml" || fail "s3-export switched on does not render its CronJob"
helm template sb helm/sunbird-rc "${base[@]}" -f "$T/cloud-values.yaml" -f "$T/sunbird-rc-overrides.yaml" > "$tmp/sb-off.yaml"
! grep -q '^kind:' "$tmp/sb-off.yaml" || fail "sunbird-rc renders objects while switched off"
on sunbird-rc
helm template sb helm/sunbird-rc "${base[@]}" -f "$T/cloud-values.yaml" -f "$tmp/sunbird-rc-on.yaml" \
  --set global.sunbirdRc.didHost=did.example.org --set global.secrets.postgres.adminPassword=x > "$tmp/sb-on.yaml"
for k in StatefulSet Deployment Job; do grep -q "^kind: $k" "$tmp/sb-on.yaml" || fail "sunbird-rc switched on does not render a $k"; done
echo "overrides: ALL PASSED"
