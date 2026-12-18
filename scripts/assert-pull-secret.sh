#!/usr/bin/env bash
# Every pod with a ghcr.io image must carry the pull secret when its image is private; old list keys must fail the render.
set -euo pipefail
cd "$(dirname "$0")/.."
T=deploy/template; [[ -d $T ]] || T=opentofu/aws/template
tmp=$(mktemp -d); ph=helm/search/charts/search/files/networks/ci_smoke.json
trap 'rm -rf "$tmp"; [[ -z "${made_ph:-}" ]] || rm -f "$ph"' EXIT
[[ -f $ph ]] || { mkdir -p "${ph%/*}"; echo '{"url": "__PUBLIC_API_URL__"}' > "$ph"; made_ph=1; }  # search needs a network file to render
R=helm/global-resources.yaml; [[ -f $R ]] || R=$T/global-resources.yaml
sed 's/private: false/private: true/' "$T/global-images.yaml" > "$tmp/private.yaml"

common=(-f "$R" -f "$tmp/private.yaml" -f "$T/global-values.yaml")
render() { helm template "$1" "helm/$1" "${@:2}" > "$tmp/$1.out"; }
render aggregator "${common[@]}" --set global.existingSecret=x --set global.networkConfigDelivery=false \
  --set web.reference.enabled=false --set aggregator-api.rbac.mode=log --set aggregator-api.instanceUpgrade.enabled=true
render keycloak "${common[@]}" --set global.existingSecret=x --set global.keycloakRealm=x --set keycloak.campaignManagerRedirectUris=https://x/cb
render signals "${common[@]}" --set-json 'api.schemas.networks=[]' --set ui.reference.enabled=false --set global.keycloakRealm=x
render notification-service "${common[@]}" --set notification-service.postgres.host=h \
  --set notification-service.config.SMTP_HOST=s --set notification-service.config.EMAIL_FROM_ADDRESS=a@b.c
render search "${common[@]}" --set global.network=ci_smoke --set global.publicHost=ci.example.com --set global.keycloakRealm=x \
  --set search.secrets.data.KEYCLOAK_CLIENT_SECRET=x
render campaign-manager -f "$R" -f "$tmp/private.yaml" --set global.enabled=true \
  --set raya-sync.enabled=true --set platform-sync.enabled=true --set app.image.tag=x --set raya-sync.image.tag=x \
  --set platform-sync.image.tag=x --set global.database.host=h.invalid --set global.database.password=x --set app.database.admin.password=x
render exchange "${common[@]}" -f "$T/exchange-overrides.yaml" --set global.existingSecret=x \
  --set exchange-frontdoor.toolbox.image.tag=x
render s3-export -f "$tmp/private.yaml" -f "$T/global-values.yaml" --set s3-export.enabled=true --set 's3-export.instances[0].id=x' \
  --set global.s3.bucket=x --set s3-export.databaseUrl=postgresql://x --set s3-export.aggDatabaseUrl=postgresql://x

python3 - "$tmp" <<'PY'
import sys, yaml
bad = []
for chart in ("aggregator", "keycloak", "signals", "notification-service", "search", "campaign-manager", "s3-export", "exchange"):
    for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{chart}.out")):
        if not d: continue
        spec = {"CronJob": lambda: d["spec"]["jobTemplate"]["spec"]["template"]["spec"]}.get(d["kind"], lambda: d["spec"]["template"]["spec"] if d["kind"] in ("Deployment", "StatefulSet", "DaemonSet", "Job") else None)()
        if not spec: continue
        imgs = [c["image"] for c in spec.get("containers", []) + spec.get("initContainers", [])]
        if any("ghcr.io" in i for i in imgs) and not spec.get("imagePullSecrets"):
            bad.append(f"{chart}: {d['kind']}/{d['metadata']['name']} {imgs}")
if bad:
    print("private ghcr.io images without imagePullSecrets:", *bad, sep="\n  ")
    sys.exit(1)
PY

out=$(helm template signals helm/signals "${common[@]}" --set-json 'global.imagePullSecrets=[{"name":"x"}]' --set-json 'api.schemas.networks=[]' \
  --set ui.reference.enabled=false --set global.keycloakRealm=x 2>&1 || true)
grep -q "imagePullSecrets lists are no longer read" <<<"$out" || { echo "old imagePullSecrets list no longer fails the render" >&2; exit 1; }
echo "pull secret assertions: ALL PASSED"
