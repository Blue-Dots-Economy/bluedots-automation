#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields (helm/CLAUDE.md,
# "Kubernetes feature fields"): which fields render at each Kubernetes version,
# and that the off values remove them.
#
# Renders with the flags the CI "Render all charts" step uses for the
# aggregator, once with rbac.mode=off and once with rbac.mode=log (the OPA and
# Envoy native sidecars), plus the instance-upgrade Job, which takes the pod
# seccomp profile from the same value.
set -euo pipefail
cd "$(dirname "$0")"
UMBRELLA=".."
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }

render() {
  helm template aggregator "$UMBRELLA" --namespace aggregator \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" \
    -f "$TPL/global-values.yaml" -f "$TPL/aggregator-overrides.yaml" \
    --set global.existingSecret=ci-smoke --set global.networkConfigDelivery=false \
    --set web.reference.enabled=false --set aggregator-api.instanceUpgrade.enabled=true "$@"
}

OFF=()
for sub in aggregator-api web worker; do
  OFF+=(--set "$sub.shutdown.preStopSleepSeconds=0" --set-json "$sub.resizePolicy=[]"
    --set "$sub.podSecurityContext.seccompProfile=null")
done
OFF+=(--set aggregator-api.service.trafficDistribution=)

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

# The sidecar containers only exist with the edge on.
sidecars() {
  if [ "$1" = log ]; then
    echo "\"preStop:edge-init\": null, \"resize:edge-init\": null, \"preStop:opa\": null, \"resize:opa\": null, \"preStop:envoy\": null, \"resize:envoy\": null,"
  fi
}

for mode in off log; do
  side="$(sidecars "$mode")"

  # 1.33: only seccomp renders; the version-guarded fields are left out.
  render --kube-version v1.33.0-eks-ci --set "aggregator-api.rbac.mode=$mode" | check "1.33 rbac=$mode" "$(cat <<EOF
{
  "Deployment/aggregator-api": {$side "grace": null, "seccomp": $SECCOMP, "preStop:api": null, "resize:api": null},
  "Deployment/aggregator-web": {"grace": null, "seccomp": $SECCOMP, "preStop:web": null, "resize:web": null},
  "Deployment/aggregator-worker": {"grace": null, "seccomp": $SECCOMP, "preStop:worker": null, "resize:worker": null},
  "Job/aggregator-api-instance-upgrade": {"prp": null, "seccomp": $SECCOMP},
  "Service/aggregator-api": {"td": null}
}
EOF
)" || fail "1.33 render, rbac.mode=$mode"

  # 1.35 in the EKS version format: fields render on the main containers only.
  # The worker has no Service, so it gets no hook and no grace period. The
  # instance-upgrade Job is not changed apart from the shared seccomp value.
  render --kube-version v1.35.2-eks-3cfe0ce --set "aggregator-api.rbac.mode=$mode" | check "1.35 rbac=$mode" "$(cat <<EOF
{
  "Deployment/aggregator-api": {$side "grace": 40, "seccomp": $SECCOMP, "preStop:api": {"seconds": 10}, "resize:api": $RESIZE},
  "Deployment/aggregator-web": {"grace": 40, "seccomp": $SECCOMP, "preStop:web": {"seconds": 10}, "resize:web": $RESIZE},
  "Deployment/aggregator-worker": {"grace": null, "seccomp": $SECCOMP, "preStop:worker": null, "resize:worker": $RESIZE},
  "Job/aggregator-api-instance-upgrade": {"prp": null, "grace": null, "seccomp": $SECCOMP},
  "Service/aggregator-api": {"td": "PreferSameZone"},
  "Service/aggregator-web": {"td": null}
}
EOF
)" || fail "1.35 render, rbac.mode=$mode"

  # 1.35 with every feature value off: none of the fields render.
  render --kube-version v1.35.2-eks-3cfe0ce --set "aggregator-api.rbac.mode=$mode" "${OFF[@]}" | check "1.35 off rbac=$mode" "$(cat <<EOF
{
  "Deployment/aggregator-api": {$side "grace": null, "seccomp": null, "preStop:api": null, "resize:api": null},
  "Deployment/aggregator-web": {"grace": null, "seccomp": null, "preStop:web": null, "resize:web": null},
  "Deployment/aggregator-worker": {"grace": null, "seccomp": null, "preStop:worker": null, "resize:worker": null},
  "Job/aggregator-api-instance-upgrade": {"prp": null, "seccomp": null},
  "Service/aggregator-api": {"td": null}
}
EOF
)" || fail "1.35 off render, rbac.mode=$mode"
done

echo "aggregator k8s-features_test: ok"
