#!/usr/bin/env bash
# Builds secrets.yaml / cloud-values.yaml from the deploy templates (cloud values via the output-file patch script) with a unique marker per value,
# renders the charts with them, and fails if a marker never reaches a rendered manifest (a mis-mapped or dropped key).
set -euo pipefail
cd "$(dirname "$0")/.."
T=deploy/template; [[ -d $T ]] || T=opentofu/aws/template
R=helm/global-resources.yaml; [[ -f $R ]] || R=$T/global-resources.yaml
secrets_tfpl=$(find . -name global-secrets.yaml.tfpl -not -path './node_modules/*' | head -1)
cloud_setter=infra/aws/modules/output-file/set-yaml-values.py
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

python3 - "$secrets_tfpl" "$tmp" "$T/cloud-values.yaml" "$T/secrets.yaml" <<'PY'
import re, sys
src, out, cloud, tmpl = sys.argv[1:5]
def fill(text):
    text = re.sub(r"^%\{.*\}\s*$\n?", "", text, flags=re.M)
    text = text.replace("${jsonencode(signals_public_hosts[0])}", '"ci.example.org"')
    return re.sub(r"\$\{jsonencode\((\w+)\)\}", lambda m: '"MARK_%s_%s"' % (m.group(1), "x" * 36), text)
import shutil; shutil.copyfile(cloud, f"{out}/cloud.yaml")  # patched below with the module's own script
if src:
    open(f"{out}/secrets.yaml", "w").write(fill(open(src).read()))
else:  # secrets.yaml is the chart-shaped file itself: every value becomes its own marker
    import yaml
    def mark(node, path=""):
        if isinstance(node, dict): return {k: mark(v, f"{path}_{k}") for k, v in node.items()}
        return "MARK_%s_%s" % (path.strip("_").replace("global_secrets_", ""), "x" * 36)
    open(f"{out}/secrets.yaml", "w").write(yaml.safe_dump(mark(yaml.safe_load(open(tmpl)))))
PY

VALUES=$(python3 -c '
import json, sys
m = lambda n: "MARK_%s_%s" % (n, "x" * 36)
print(json.dumps({"global.s3.region": m("cloud_storage_region"), "global.s3.bucket": m("storage_bucket_public"), "global.database.host": m("campaign_manager_db_host"),
  "global.cloud.iam.appRoleArn": m("app_sa_role_arn"), "global.cloud.postgres.host": m("postgres_host"), "global.cloud.signals.publicHost": "ci.example.org",
  "global.cloud.signals.hostBindings": m("signals_host_bindings"), "global.cloud.signals.allowedOrigins": m("signals_allowed_origins"), "global.cloud.signals.network": m("signals_network")}))') \
  python3 "$cloud_setter" "$tmp/cloud.yaml"

base=(-f "$R" -f "$T/global-images.yaml" -f "$T/global-values.yaml" -f "$tmp/cloud.yaml" -f "$tmp/secrets.yaml")
render() { helm template "$1" "helm/$1" "${base[@]}" "${@:2}" > "$tmp/${OUT:-$1}.out"; }
render common-services --set postgresBootstrap.registryRole.enabled=true --set minio.enabled=true
render monitoring --set alerting.discord.enabled=true
render keycloak --set global.keycloakRealm=x --set keycloak.smsProvider=http
render signals --set-json 'api.schemas.networks=[]' --set ui.reference.enabled=false --set notification-service.postgres.host=h \
  --set ui.runtimeConfig.VITE_MAP_PROVIDER=mappls --set api.config.MAP_PROVIDER=mappls
# Map keys render per provider: render signals with google-maps too.
OUT=signals-google render signals --set-json 'api.schemas.networks=[]' --set ui.reference.enabled=false --set notification-service.postgres.host=h \
  --set ui.runtimeConfig.VITE_MAP_PROVIDER=google-maps --set api.config.MAP_PROVIDER=google-maps
render aggregator --set global.networkConfigDelivery=false --set web.reference.enabled=false --set web.mapProvider=mappls
render notification-service --set notification-service.postgres.host=h --set notification-service.config.SMTP_HOST=s \
  --set notification-service.config.EMAIL_FROM_ADDRESS=a@b.c --set notification-service.config.SMS_PROVIDER=pinnacle
render search --set search.networkSchemasConfigMap=x
render campaign-manager --set global.enabled=true --set raya-sync.enabled=true --set platform-sync.enabled=true \
  --set app.image.tag=x --set raya-sync.image.tag=x --set platform-sync.image.tag=x
render s3-export --set s3-export.enabled=true --set 's3-export.instances[0].id=x'

python3 - "$tmp" "${1:-}" <<'PY'
import base64, glob, os, re, sys
tmp, mode = sys.argv[1:3]
golden = "scripts/assert-generated-values.expected"
marks = sorted(set(re.findall(r"MARK_\w+?(?=_x{36})", open(f"{tmp}/secrets.yaml").read() + open(f"{tmp}/cloud.yaml").read())))
lines = []
for f in sorted(glob.glob(f"{tmp}/*.out")):
    text = open(f).read()
    # Secret data may be base64-encoded in the manifests.
    for blob in re.findall(r'^\s+[\w.-]+: "?([A-Za-z0-9+/=]{16,})"?$', text, flags=re.M):
        try: text += base64.b64decode(blob).decode("utf-8", "ignore")
        except Exception: pass
    for m in marks:
        n = text.count(m + "_x")
        if n: lines.append(f"{os.path.basename(f)[:-4]} {m[5:]} {n}")
unused = [m[5:] for m in marks if not m.startswith("MARK_ghcr_") and not any(l.split()[1] == m[5:] for l in lines)]  # ghcr_* is read by install, not a chart
if unused: sys.exit("::error::generated values never reach a rendered chart: " + ", ".join(unused))
out = "\n".join(lines) + "\n"
if mode == "--update": open(golden, "w").write(out); sys.exit(f"wrote {golden}")
if out != open(golden).read():
    import difflib
    sys.exit("::error::where generated values land changed (rerun with --update if intended):\n" + "".join(difflib.unified_diff(open(golden).read().splitlines(1), out.splitlines(1), "expected", "rendered")))
print(f"generated values: {len(marks)} values, placement unchanged")
PY
