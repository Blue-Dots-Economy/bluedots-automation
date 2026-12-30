#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields in the first-party
# common-services templates: preStop sleep, resizePolicy, seccompProfile and
# the hook Job policies. Each case passes --kube-version, because helm template
# otherwise uses Helm's own default version.
set -euo pipefail
cd "$(dirname "$0")"
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }
out="$(mktemp)"
trap 'rm -f "$out"' EXIT

# The CI "Render all charts" flags, plus dbExtensions.enabled so the
# pg-ensure-extensions Job renders too.
render() {
  helm template common-services .. --namespace common-services \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" \
    -f "$TPL/global-values.yaml" -f "$TPL/common-services-overrides.yaml" \
    --set postgresql.enabled=true --set postgresBootstrap.enabled=true \
    --set rdsRelay.enabled=true --set postgres.host=ci-smoke.invalid \
    --set credentials.postgresAdminPassword=ci-smoke --set credentials.notificationPassword=ci-smoke \
    --set clusterAutoscaler.enabled=true --set clusterAutoscaler.clusterName=ci-smoke \
    --set clusterAutoscaler.awsRegion=ap-south-1 \
    --set clusterAutoscaler.serviceAccount.roleArn=arn:aws:iam::000000000000:role/ci-smoke \
    --set dbExtensions.enabled=true \
    --show-only templates/rds-relay.yaml --show-only templates/cluster-autoscaler.yaml \
    --show-only templates/postgres-bootstrap-job.yaml --show-only templates/postgres-extensions-job.yaml \
    "$@" > "$out" || fail "render failed: $*"
}
OFF=(--set rdsRelay.shutdown.preStopSleepSeconds=0 --set-json 'rdsRelay.resizePolicy=[]'
  --set clusterAutoscaler.shutdown.preStopSleepSeconds=0 --set-json 'clusterAutoscaler.resizePolicy=[]'
  --set clusterAutoscaler.podSecurityContext.seccompProfile=null
  --set jobs.podReplacementPolicy= --set jobs.podFailurePolicy.enabled=false)

# check <case>: old (1.33), new (1.35 defaults), off (1.35, values off),
# norepl (1.35, podReplacementPolicy "" only).
check() {
  python3 - "$1" "$out" <<'PY' || fail "case $1"
import sys, yaml
case, path = sys.argv[1], sys.argv[2]
objs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(path)) if d}
errs = []
def get(kind, name):
    o = objs.get((kind, name))
    if o is None:
        errs.append(f"{kind}/{name} not rendered")
        return {}
    return o
def expect(label, actual, want):
    if actual != want:
        errs.append(f"{label}: got {actual!r}, want {want!r}")

RESIZE = [{"resourceName": "cpu", "restartPolicy": "NotRequired"},
          {"resourceName": "memory", "restartPolicy": "RestartContainer"}]
new = case in ("new", "norepl")
jobs = case == "new"

relay = get("Deployment", "rds-relay")["spec"]["template"]["spec"]
socat = relay["containers"][0]
expect("rds-relay seccomp", relay["securityContext"].get("seccompProfile"), {"type": "RuntimeDefault"})
expect("rds-relay grace", relay.get("terminationGracePeriodSeconds"), 40 if new else None)
expect("rds-relay preStop", socat.get("lifecycle"), {"preStop": {"sleep": {"seconds": 10}}} if new else None)
expect("rds-relay resizePolicy", socat.get("resizePolicy"), RESIZE if new else None)
for c in relay["containers"][1:]:
    expect(f"rds-relay {c['name']} lifecycle", c.get("lifecycle"), None)
    expect(f"rds-relay {c['name']} resizePolicy", c.get("resizePolicy"), None)

ca = get("Deployment", "common-services-cluster-autoscaler")["spec"]["template"]["spec"]
expect("autoscaler seccomp", ca["securityContext"].get("seccompProfile"),
       None if case == "off" else {"type": "RuntimeDefault"})
expect("autoscaler grace", ca.get("terminationGracePeriodSeconds"), None)
expect("autoscaler preStop", ca["containers"][0].get("lifecycle"), None)
expect("autoscaler resizePolicy", ca["containers"][0].get("resizePolicy"), RESIZE if new else None)

for name in ("common-services-postgres-bootstrap", "common-services-pg-ensure-extensions"):
    spec = get("Job", name).get("spec", {})
    expect(f"{name} podReplacementPolicy", spec.get("podReplacementPolicy"), "Failed" if jobs else None)
    expect(f"{name} podFailurePolicy", spec.get("podFailurePolicy"),
           {"rules": [{"action": "Ignore", "onPodConditions": [{"type": "DisruptionTarget"}]}]} if jobs else None)

if errs:
    print("\n".join(errs), file=sys.stderr)
    sys.exit(1)
PY
}

render --kube-version v1.33.0-eks-ci; check old
render --kube-version v1.35.2-eks-3cfe0ce; check new
render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}"; check off
# podFailurePolicy needs podReplacementPolicy Failed, so "" removes both.
render --kube-version v1.35.2-eks-3cfe0ce --set jobs.podReplacementPolicy=; check norepl
echo "common-services k8s-features_test: ok"
