#!/usr/bin/env bash
# Builds global-secrets.yaml / global-cloud-values.yaml from the opentofu templates with a unique marker per value,
# renders the charts with them, and fails if a marker never reaches a rendered manifest (a mis-mapped or dropped key).
set -euo pipefail
cd "$(dirname "$0")/.."
T=deploy/template; [[ -d $T ]] || T=opentofu/aws/template
R=helm/global-resources.yaml; [[ -f $R ]] || R=$T/global-resources.yaml
tf_dir=$(dirname "$(find . -name global-secrets.yaml.tfpl -not -path './node_modules/*' | head -1)")
cloud_tfpl=$(find "$tf_dir" -name '*cloud-values.yaml.tfpl' | head -1)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

python3 - "$tf_dir" "$tmp" "$cloud_tfpl" <<'PY'
import re, sys
src, out, cloud = sys.argv[1:4]
def fill(text):
    text = re.sub(r"^%\{.*\}\s*$\n?", "", text, flags=re.M)
    text = text.replace("${jsonencode(signals_public_hosts[0])}", '"ci.example.org"')
    return re.sub(r"\$\{jsonencode\((\w+)\)\}", lambda m: '"MARK_%s_%s"' % (m.group(1), "x" * 36), text)
for path, dst in ((f"{src}/global-secrets.yaml.tfpl", "secrets.yaml"), (cloud, "cloud.yaml")):
    open(f"{out}/{dst}", "w").write(fill(open(path).read()))
PY

base=(-f "$R" -f "$T/global-images.yaml" -f "$T/global-values.yaml" -f "$tmp/cloud.yaml" -f "$tmp/secrets.yaml")
render() { helm template "$1" "helm/$1" "${base[@]}" "${@:2}" > "$tmp/$1.out"; }
render common-services
render monitoring --set alerting.discord.enabled=true
render keycloak --set global.keycloakRealm=x --set keycloak.smsProvider=http
render signals --set-json 'api.schemas.networks=[]' --set ui.reference.enabled=false --set notification-service.postgres.host=h \
  --set ui.runtimeConfig.VITE_MAP_PROVIDER=mappls --set api.config.MAP_PROVIDER=mappls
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
unused = [m[5:] for m in marks if not any(l.split()[1] == m[5:] for l in lines)]
if unused: sys.exit("::error::generated values never reach a rendered chart: " + ", ".join(unused))
out = "\n".join(lines) + "\n"
if mode == "--update": open(golden, "w").write(out); sys.exit(f"wrote {golden}")
if out != open(golden).read():
    import difflib
    sys.exit("::error::where generated values land changed (rerun with --update if intended):\n" + "".join(difflib.unified_diff(open(golden).read().splitlines(1), out.splitlines(1), "expected", "rendered")))
print(f"generated values: {len(marks)} values, placement unchanged")
PY
