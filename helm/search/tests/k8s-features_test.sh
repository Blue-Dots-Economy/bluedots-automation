#!/usr/bin/env bash
# Render assertions for the Kubernetes feature fields (helm/CLAUDE.md,
# "Kubernetes feature fields"): which fields render at each Kubernetes version,
# and that the off values remove them.
#
# Renders with the flags the CI "Render all charts" step uses for search, plus
# the reranker so its container is checked too.
set -euo pipefail
cd "$(dirname "$0")"
UMBRELLA=".."
TPL="../../../deploy/template"
fail() { echo "FAIL: $*" >&2; exit 1; }

render() {
  helm template search "$UMBRELLA" --namespace bd-discover \
    -f "$TPL/global-resources.yaml" -f "$TPL/global-images.yaml" -f "$TPL/global-values.yaml" \
    --set search.networkSchemasConfigMap=ci-smoke \
    --set search.secrets.data.KEYCLOAK_CLIENT_SECRET=ci-smoke \
    --set search-embeddings.reranker.enabled=true "$@"
}

OFF=(
  --set search.api.shutdown.preStopSleepSeconds=0 --set search-embeddings.shutdown.preStopSleepSeconds=0
  --set-json 'search.resizePolicy=[]' --set-json 'search-embeddings.resizePolicy=[]'
  --set search.podSecurityContext.seccompProfile=null --set search-embeddings.podSecurityContext.seccompProfile=null
)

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
  "Deployment/search-api": {"grace": null, "seccomp": $SECCOMP, "preStop:api": null, "resize:api": null},
  "Deployment/search-worker": {"grace": null, "seccomp": $SECCOMP, "preStop:worker": null, "resize:worker": null},
  "Deployment/search-embeddings": {"grace": null, "seccomp": $SECCOMP,
    "preStop:tei-embeddings": null, "resize:tei-embeddings": null, "preStop:tei-reranker": null, "resize:tei-reranker": null}
}
EOF
)" || fail "1.33 render"

# 1.35 in the EKS version format: every field renders with its default. The
# worker has no Service, so it gets no hook and no grace period.
render --kube-version v1.35.2-eks-3cfe0ce | check "1.35" "$(cat <<EOF
{
  "Deployment/search-api": {"grace": 40, "seccomp": $SECCOMP, "preStop:api": {"seconds": 10}, "resize:api": $RESIZE},
  "Deployment/search-worker": {"grace": null, "seccomp": $SECCOMP, "preStop:worker": null, "resize:worker": $RESIZE},
  "Deployment/search-embeddings": {"grace": 40, "seccomp": $SECCOMP,
    "preStop:tei-embeddings": {"seconds": 10}, "resize:tei-embeddings": $RESIZE,
    "preStop:tei-reranker": {"seconds": 10}, "resize:tei-reranker": $RESIZE}
}
EOF
)" || fail "1.35 render"

# 1.35 with every feature value off: none of the fields render, and the
# embeddings pod has no securityContext at all.
out="$(render --kube-version v1.35.2-eks-3cfe0ce "${OFF[@]}")"
check "1.35 off" '{
  "Deployment/search-api": {"grace": null, "seccomp": null, "preStop:api": null, "resize:api": null},
  "Deployment/search-worker": {"grace": null, "seccomp": null, "preStop:worker": null, "resize:worker": null},
  "Deployment/search-embeddings": {"grace": null, "seccomp": null,
    "preStop:tei-embeddings": null, "resize:tei-embeddings": null, "preStop:tei-reranker": null, "resize:tei-reranker": null}
}' <<<"$out" || fail "1.35 off render"
python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "search-embeddings":
        sys.exit("securityContext" in d["spec"]["template"]["spec"])
' <<<"$out" || fail "1.35 off: search-embeddings still has a pod securityContext"

echo "search k8s-features_test: ok"
