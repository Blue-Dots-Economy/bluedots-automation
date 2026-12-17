#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields (helm/CLAUDE.md,
# "Kubernetes feature fields"): which fields render at each Kubernetes version,
# and that the off values remove them.
#
# Renders with the flags the CI "Render all charts" step uses for signals.
set -euo pipefail
cd "$(dirname "$0")"
UMBRELLA=".."
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }

render() {
  helm template signals "$UMBRELLA" --namespace signals \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" \
    -f "$TPL/global-values.yaml" -f "$TPL/signals-overrides.yaml" \
    --set-json 'api.schemas.networks=[]' --set ui.reference.enabled=false "$@"
}

OFF=(
  --set api.shutdown.preStopSleepSeconds=0 --set ui.shutdown.preStopSleepSeconds=0
  --set-json 'api.resizePolicy=[]' --set-json 'ui.resizePolicy=[]'
  --set api.podSecurityContext.seccompProfile=null --set ui.podSecurityContext.seccompProfile=null
  --set api.jobs.podReplacementPolicy= --set api.service.trafficDistribution=
)

# check <label> <expected JSON>: reads a render on stdin. The JSON maps
# "Kind/name" to the expected fields; null means the field must be absent.
# Fields: grace, seccomp, prp (podReplacementPolicy), td (trafficDistribution),
# preStop:<container>, resize:<container>.
check() {
  python3 -c '
import json, sys, yaml
label, want = sys.argv[1], json.loads(sys.argv[2])
got = {}
for d in yaml.safe_load_all(sys.stdin):
    if not d:
        continue
    key = "%s/%s" % (d["kind"], d["metadata"]["name"])
    spec = d.get("spec") or {}
    f = {}
    if d["kind"] == "Service":
        f["td"] = spec.get("trafficDistribution")
    if d["kind"] == "Job":
        f["prp"] = spec.get("podReplacementPolicy")
    pod = (spec.get("template") or {}).get("spec")
    if pod:
        f["grace"] = pod.get("terminationGracePeriodSeconds")
        f["seccomp"] = (pod.get("securityContext") or {}).get("seccompProfile")
        for c in pod.get("initContainers", []) + pod["containers"]:
            f["preStop:" + c["name"]] = ((c.get("lifecycle") or {}).get("preStop") or {}).get("sleep")
            f["resize:" + c["name"]] = c.get("resizePolicy")
    got[key] = f
errors = []
for key, fields in want.items():
    if key not in got:
        errors.append("%s: not rendered" % key)
        continue
    for name, value in fields.items():
        if name not in got[key]:
            errors.append("%s: no container or field for %s" % (key, name))
        elif got[key][name] != value:
            errors.append("%s %s: got %r, want %r" % (key, name, got[key][name], value))
if errors:
    sys.exit("FAIL [%s]\n  " % label + "\n  ".join(errors))
' "$@"
}

SECCOMP='{"type": "RuntimeDefault"}'
RESIZE='[{"resourceName": "cpu", "restartPolicy": "NotRequired"}, {"resourceName": "memory", "restartPolicy": "RestartContainer"}]'

# 1.33: only seccomp renders; the version-guarded fields are left out.
render --kube-version v1.33.0-eks-ci | check "1.33" "$(cat <<EOF
{
  "Deployment/signals-api": {"grace": null, "seccomp": $SECCOMP, "preStop:api": null, "resize:api": null},
  "Deployment/signals-ui": {"grace": null, "seccomp": $SECCOMP, "preStop:ui": null, "resize:ui": null},
  "Job/signals-api-migrate": {"prp": null, "seccomp": $SECCOMP},
  "Service/signals-api": {"td": null}
}
EOF
)" || fail "1.33 render"

# 1.35 in the EKS version format: every field renders with its default.
render --kube-version v1.35.2-eks-3cfe0ce | check "1.35" "$(cat <<EOF
{
  "Deployment/signals-api": {"grace": 40, "seccomp": $SECCOMP, "preStop:api": {"seconds": 10}, "resize:api": $RESIZE},
  "Deployment/signals-ui": {"grace": 40, "seccomp": $SECCOMP, "preStop:ui": {"seconds": 10}, "resize:ui": $RESIZE},
  "Job/signals-api-migrate": {"prp": "Failed", "seccomp": $SECCOMP, "preStop:provision": null, "resize:provision": null},
  "Service/signals-api": {"td": "PreferSameZone"},
  "Service/signals-ui": {"td": null}
}
EOF
)" || fail "1.35 render"

# 1.35 with every feature value off: none of the fields render.
render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}" | check "1.35 off" '{
  "Deployment/signals-api": {"grace": null, "seccomp": null, "preStop:api": null, "resize:api": null},
  "Deployment/signals-ui": {"grace": null, "seccomp": null, "preStop:ui": null, "resize:ui": null},
  "Job/signals-api-migrate": {"prp": null, "seccomp": null},
  "Service/signals-api": {"td": null}
}' || fail "1.35 off render"

echo "signals k8s-features_test: ok"
