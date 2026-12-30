#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields in the keycloak chart:
# resizePolicy and seccompProfile on the Deployment, podReplacementPolicy on the
# init Job, and no preStop hook by default (the Deployment uses Recreate).
# Each case passes --kube-version, because helm template otherwise uses Helm's
# own default version.
set -euo pipefail
cd "$(dirname "$0")"
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }
out="$(mktemp)"
trap 'rm -f "$out"' EXIT

# The CI "Render all charts" flags.
render() {
  helm template keycloak .. --namespace common-services \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" \
    -f "$TPL/global-values.yaml" -f "$TPL/keycloak-overrides.yaml" \
    --set global.existingSecret=ci-smoke --set global.keycloakRealm=ci-smoke \
    --show-only charts/keycloak/templates/deployment.yaml \
    --show-only templates/job-keycloak-init.yaml \
    "$@" > "$out" || fail "render failed: $*"
}
OFF=(--set-json 'keycloak.resizePolicy=[]' --set keycloak.podSecurityContext.seccompProfile=null
  --set jobs.podReplacementPolicy=)

# check <case>: old (1.33), new (1.35 defaults), off (1.35, values off),
# sleep (1.35 with keycloak.shutdown.preStopSleepSeconds=5).
check() {
  python3 - "$1" "$out" <<'PY' || fail "case $1"
import sys, yaml
case, path = sys.argv[1], sys.argv[2]
objs = {d["kind"]: d for d in yaml.safe_load_all(open(path)) if d}
errs = []
def expect(label, actual, want):
    if actual != want:
        errs.append(f"{label}: got {actual!r}, want {want!r}")

RESIZE = [{"resourceName": "cpu", "restartPolicy": "NotRequired"},
          {"resourceName": "memory", "restartPolicy": "RestartContainer"}]
new = case in ("new", "sleep")

pod = objs["Deployment"]["spec"]["template"]["spec"]
kc = pod["containers"][0]
expect("pod securityContext", pod["securityContext"],
       {"fsGroup": 0} if case == "off" else {"fsGroup": 0, "seccompProfile": {"type": "RuntimeDefault"}})
expect("grace", pod.get("terminationGracePeriodSeconds"), 40 if case == "sleep" else None)
expect("preStop", kc.get("lifecycle"), {"preStop": {"sleep": {"seconds": 5}}} if case == "sleep" else None)
expect("resizePolicy", kc.get("resizePolicy"), RESIZE if new else None)
for c in pod.get("initContainers", []):
    expect(f"{c['name']} resizePolicy", c.get("resizePolicy"), None)

job = objs["Job"]["spec"]
expect("init Job podReplacementPolicy", job.get("podReplacementPolicy"), "Failed" if new else None)
expect("init Job podFailurePolicy", job.get("podFailurePolicy"), None)

if errs:
    print("\n".join(errs), file=sys.stderr)
    sys.exit(1)
PY
}

render --kube-version v1.33.0-eks-ci; check old
render --kube-version v1.35.2-eks-3cfe0ce; check new
render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}"; check off
render --kube-version v1.35.2-eks-3cfe0ce --set keycloak.shutdown.preStopSleepSeconds=5; check sleep
echo "keycloak k8s-features_test: ok"
