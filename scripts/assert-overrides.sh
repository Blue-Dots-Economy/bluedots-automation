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

cs=(helm template cs helm/common-services "${base[@]}" -f "$T/common-services-overrides.yaml" --set postgres.host=h.invalid --set credentials.postgresAdminPassword=x --set credentials.notificationPassword=x)
"${cs[@]}" > "$tmp/cs.yaml"
grep -q 'Source: platform/charts/postgresql' "$tmp/cs.yaml" || fail "common-services overrides do not render in-cluster Postgres"
sed 's/^\(postgresql:\)/\1/; /^postgresql:/,/^$/ s/enabled: true/enabled: false/' "$T/common-services-overrides.yaml" > "$tmp/cs-off.yaml"
helm template cs helm/common-services "${base[@]}" -f "$tmp/cs-off.yaml" --set postgres.host=h.invalid --set credentials.postgresAdminPassword=x --set credentials.notificationPassword=x > "$tmp/cs2.yaml"
! grep -q 'Source: platform/charts/postgresql' "$tmp/cs2.yaml" || fail "postgresql.enabled=false still renders in-cluster Postgres"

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
echo "overrides: ALL PASSED"
