#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields: the app Deployment's
# preStop sleep, grace period, resizePolicy and seccomp profile, and the hook
# Jobs' podReplacementPolicy and podFailurePolicy.
#
# Three renders: below the version guards (only seccomp), on an EKS 1.35
# version string (every field), and on 1.35 with the values off (none).
set -euo pipefail
cd "$(dirname "$0")"
UMBRELLA=".."
TPL="../../../deploy/template"

# The chart is off by default; turn on app and platform-sync with placeholder required values.
render() {
  helm template campaign-manager "$UMBRELLA" -f "$TPL/global-resources.yaml" \
    --set global.enabled=true --set platform-sync.enabled=true \
    --set app.image.tag=ci-smoke --set platform-sync.image.tag=ci-smoke \
    --set global.database.host=ci-smoke.invalid --set global.database.password=ci-smoke \
    --set app.database.admin.password=ci-smoke "$@"
}

OFF=(
  --set app.shutdown.preStopSleepSeconds=0
  --set-json 'app.resizePolicy=[]'
  --set app.podSecurityContext.seccompProfile=null
  --set app.jobs.podReplacementPolicy=
  --set app.jobs.podFailurePolicy.enabled=false
  --set platform-sync.jobs.podReplacementPolicy=
  --set platform-sync.jobs.podFailurePolicy.enabled=false
)

check() {
  python3 -c '
import sys, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
def find(kind, name):
    for d in docs:
        if d["kind"] == kind and d["metadata"]["name"] == name:
            return d
    sys.exit(f"FAIL [{mode}]: {kind} {name} not rendered")
errors = []
def expect(cond, msg):
    if not cond:
        errors.append(msg)

dep = find("Deployment", "campaign-manager-app")
pod = dep["spec"]["template"]["spec"]
c = pod["containers"][0]
ignore = {"action": "Ignore", "onPodConditions": [{"type": "DisruptionTarget"}]}
fail3 = {"action": "FailJob", "onExitCodes": {"containerName": "dbinit", "operator": "In", "values": [3]}}
jobs = {
    "campaign-manager-app-dbinit": [ignore, fail3],
    "campaign-manager-app-migrate": [ignore],
    "campaign-manager-platform-sync-schema": [ignore],
}

if mode == "on":
    expect(c.get("lifecycle") == {"preStop": {"sleep": {"seconds": 10}}}, "preStop sleep: %s" % c.get("lifecycle"))
    expect(pod.get("terminationGracePeriodSeconds") == 40, "terminationGracePeriodSeconds is not 40")
    expect(c.get("resizePolicy") == [
        {"resourceName": "cpu", "restartPolicy": "NotRequired"},
        {"resourceName": "memory", "restartPolicy": "RestartContainer"},
    ], "resizePolicy: %s" % c.get("resizePolicy"))
else:
    for k in ("lifecycle", "resizePolicy"):
        expect(k not in c, f"container has {k}")
    expect("terminationGracePeriodSeconds" not in pod, "pod has terminationGracePeriodSeconds")

if mode == "off":
    expect("securityContext" not in pod, "pod has securityContext")
else:
    expect(pod.get("securityContext") == {"seccompProfile": {"type": "RuntimeDefault"}},
           "pod securityContext: %s" % pod.get("securityContext"))

for name, rules in jobs.items():
    spec = find("Job", name)["spec"]
    expect(spec["template"]["spec"]["restartPolicy"] == "Never", f"{name} restartPolicy is not Never")
    if mode == "on":
        expect(spec.get("podReplacementPolicy") == "Failed", f"{name} podReplacementPolicy is not Failed")
        expect(spec.get("podFailurePolicy") == {"rules": rules}, "{name} podFailurePolicy: %s" % spec.get("podFailurePolicy"))
    else:
        for k in ("podReplacementPolicy", "podFailurePolicy"):
            expect(k not in spec, f"{name} has {k}")

if errors:
    sys.exit("\n".join(f"FAIL [{mode}]: {e}" for e in errors))
' "$1"
}

render --kube-version v1.33.0-eks-ci | check below
render --kube-version v1.35.2-eks-3cfe0ce | check on
render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}" | check off

# podFailurePolicy needs podReplacementPolicy Failed; with the policy off, no Job carries either.
out="$(render --kube-version v1.35.2-eks-3cfe0ce --set app.jobs.podReplacementPolicy= --set platform-sync.jobs.podReplacementPolicy=)"
if grep -qE 'podFailurePolicy|podReplacementPolicy' <<<"$out"; then
  echo "FAIL: podFailurePolicy rendered without podReplacementPolicy Failed" >&2; exit 1
fi
echo "campaign-manager k8s-features_test: ok"
