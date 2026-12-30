#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields on the notification-service
# Deployment: preStop sleep, terminationGracePeriodSeconds, resizePolicy and
# seccompProfile. Each case passes --kube-version, because helm template
# otherwise uses Helm's own default version.
set -euo pipefail
cd "$(dirname "$0")"
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }
out="$(mktemp)"
trap 'rm -f "$out"' EXIT

# The CI "Render all charts" flags.
render() {
  helm template notification-service .. --namespace bd-notifications \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" \
    -f "$TPL/global-values.yaml" -f "$TPL/notification-service-overrides.yaml" \
    --set notification-service.postgres.host=ci-smoke.invalid \
    --show-only charts/notification-service/templates/deployment.yaml \
    "$@" > "$out" || fail "render failed: $*"
}
OFF=(--set notification-service.shutdown.preStopSleepSeconds=0
  --set-json 'notification-service.resizePolicy=[]'
  --set notification-service.podSecurityContext.seccompProfile=null)

# check <case>: old (1.33), new (1.35 defaults), off (1.35, values off).
check() {
  python3 - "$1" "$out" <<'PY' || fail "case $1"
import sys, yaml
case, path = sys.argv[1], sys.argv[2]
dep = next(d for d in yaml.safe_load_all(open(path)) if d)
errs = []
def expect(label, actual, want):
    if actual != want:
        errs.append(f"{label}: got {actual!r}, want {want!r}")

RESIZE = [{"resourceName": "cpu", "restartPolicy": "NotRequired"},
          {"resourceName": "memory", "restartPolicy": "RestartContainer"}]
new = case == "new"

pod = dep["spec"]["template"]["spec"]
ns = pod["containers"][0]
base = {"fsGroup": 1000, "runAsNonRoot": True, "runAsUser": 1000}
expect("pod securityContext", pod["securityContext"],
       base if case == "off" else dict(base, seccompProfile={"type": "RuntimeDefault"}))
expect("grace", pod.get("terminationGracePeriodSeconds"), 40 if new else None)
expect("preStop", ns.get("lifecycle"), {"preStop": {"sleep": {"seconds": 10}}} if new else None)
expect("resizePolicy", ns.get("resizePolicy"), RESIZE if new else None)

if errs:
    print("\n".join(errs), file=sys.stderr)
    sys.exit(1)
PY
}

render --kube-version v1.33.0-eks-ci; check old
render --kube-version v1.35.2-eks-3cfe0ce; check new
render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}"; check off
echo "notification-service k8s-features_test: ok"
