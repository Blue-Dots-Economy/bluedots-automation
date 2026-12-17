#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields on the identity database
# Job: podReplacementPolicy and podFailurePolicy. The Job's pod seccomp profile
# is fixed in the template and renders in every case.
#
# Three renders: below the version guard (no policy fields), on an EKS 1.35
# version string (both fields), and on 1.35 with the values off (none).
set -euo pipefail
cd "$(dirname "$0")"
UMBRELLA=".."
TPL="../../../deploy/template"

# The chart is off by default; turn it on the way CI renders it.
render() {
  helm template sunbird-rc "$UMBRELLA" --namespace sunbird-rc -f "$TPL/global-resources.yaml" \
    -f "$TPL/global-images.yaml" -f "$TPL/global-values.yaml" -f "$TPL/cloud-values.yaml" \
    --set vault.enabled=true --set identity-service.enabled=true \
    --set global.sunbirdRc.didHost=did.ci-smoke.invalid \
    --set global.secrets.postgres.adminPassword=ci-smoke \
    --show-only templates/identity-db-init-job.yaml "$@"
}

check() {
  python3 -c '
import sys, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
jobs = [d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == "sunbird-rc-identity-service-dbinit"]
if len(jobs) != 1:
    sys.exit("FAIL [%s]: identity dbinit Job not rendered" % mode)
spec = jobs[0]["spec"]
pod = spec["template"]["spec"]
errors = []
def expect(cond, msg):
    if not cond:
        errors.append(msg)
expect(pod["restartPolicy"] == "Never", "restartPolicy is not Never")
expect(pod.get("securityContext", {}).get("seccompProfile") == {"type": "RuntimeDefault"}, "pod seccompProfile missing")
if mode == "on":
    expect(spec.get("podReplacementPolicy") == "Failed", "podReplacementPolicy is not Failed")
    expect(spec.get("podFailurePolicy") == {"rules": [
        {"action": "Ignore", "onPodConditions": [{"type": "DisruptionTarget"}]},
        {"action": "FailJob", "onExitCodes": {"containerName": "dbinit", "operator": "In", "values": [3]}},
    ]}, "podFailurePolicy: %s" % spec.get("podFailurePolicy"))
    expect(pod["containers"][0]["name"] == "dbinit", "container is not named dbinit")
else:
    for k in ("podReplacementPolicy", "podFailurePolicy"):
        expect(k not in spec, "Job has %s" % k)
if errors:
    sys.exit("\n".join("FAIL [%s]: %s" % (mode, e) for e in errors))
' "$1"
}

render --kube-version v1.33.0-eks-ci | check below
render --kube-version v1.35.2-eks-3cfe0ce | check on
render --kube-version v1.35.2-eks-3cfe0ce \
  --set jobs.podReplacementPolicy= --set jobs.podFailurePolicy.enabled=false | check off

# podFailurePolicy needs podReplacementPolicy Failed; with the policy off, neither renders.
out="$(render --kube-version v1.35.2-eks-3cfe0ce --set jobs.podReplacementPolicy=)"
if grep -qE 'podFailurePolicy|podReplacementPolicy' <<<"$out"; then
  echo "FAIL: podFailurePolicy rendered without podReplacementPolicy Failed" >&2; exit 1
fi
echo "sunbird-rc k8s-features_test: ok"
