#!/usr/bin/env bash
# Creates a test namespace and pod pulled from Harbor, checks pod outbound access, then deletes the namespace.
# Usage: GHCR_PAT=<harbor-password> check-cluster-pull-egress.sh <kubeconfig> [--keep]
# Optional env: PG_HOST, SMS_URL, PUBLIC_HOST (hairpin), SMTP_HOST/SMTP_PORT, TEST_IMAGE, NAMESPACE_LABELS, PULL_TIMEOUT
T=15; PULL_T="${PULL_TIMEOUT:-120}"; NS=bluedots-prereq-check; POD=prereq-check; SECRET=prereq-pull
pass=0; fail=0; warn=0
ok()  { printf 'PASS  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL  %s\n' "$1"; fail=$((fail+1)); }
opt() { printf 'WARN  %s\n' "$1"; warn=$((warn+1)); }
summary() { printf '\n%d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"; [ "$fail" -eq 0 ]; }
stop() { bad "$1"; summary; exit 1; }

KC="${1:-}"; KEEP="${2:-}"
[ -n "$KC" ] && [ -f "$KC" ] || { echo "Usage: GHCR_PAT=<harbor-password> $0 <kubeconfig> [--keep]"; exit 1; }
k() { timeout "$T" kubectl --kubeconfig "$KC" --request-timeout="${T}s" "$@"; }

VKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_DIR="${ENV_DIR:-$VKS_DIR/$(cat "$VKS_DIR/.active-env" 2>/dev/null || echo dev-cluster)}"
[ -f "$ENV_DIR/env.sh" ] && source "$ENV_DIR/env.sh"
GV="$ENV_DIR/global-values.yaml"
anchor() { sed -n "s/^_$1: *&[a-z_]* *\"\{0,1\}\([^\" #]*\).*/\1/p" "$GV" 2>/dev/null | head -1; }
SMTP_HOST="${SMTP_HOST:-$(anchor smtp_host)}"; SMTP_PORT="${SMTP_PORT:-$(anchor smtp_port)}"
TEST_IMAGE="${TEST_IMAGE:-${IMAGE_REGISTRY:-}/curlimages/curl:8.24.0}"
echo "kubeconfig: $KC"; echo "env dir:    $ENV_DIR"; echo "test image: $TEST_IMAGE"

for v in IMAGE_REGISTRY GHCR_SERVER GHCR_USER GHCR_PAT; do
  [ -n "${!v:-}" ] || stop "$v is not set (IMAGE_REGISTRY, GHCR_SERVER, GHCR_USER in env.sh; export GHCR_PAT)"
done

echo "== Namespace and pull secret"
k get nodes >/dev/null 2>&1 || stop "cluster not reachable"
cleanup() { [ "$KEEP" = --keep ] && { echo "kept namespace $NS"; return; }
  k delete ns "$NS" --wait=false >/dev/null 2>&1 && echo "deleted namespace $NS"; }
k get ns "$NS" >/dev/null 2>&1 || k create ns "$NS" >/dev/null 2>&1 || stop "cannot create namespace $NS"
trap cleanup EXIT
ok "namespace $NS"
# shellcheck disable=SC2086
[ -z "${NAMESPACE_LABELS:-}" ] || { k label ns "$NS" $NAMESPACE_LABELS --overwrite >/dev/null 2>&1 && ok "labels $NAMESPACE_LABELS" || stop "cannot label namespace"; }
k -n "$NS" create secret docker-registry "$SECRET" --docker-server="$GHCR_SERVER" \
  --docker-username="$GHCR_USER" --docker-password="$GHCR_PAT" --dry-run=client -o yaml 2>/dev/null \
  | k apply -f - >/dev/null 2>&1 && ok "pull secret created" || stop "cannot create pull secret"

echo "== Pull image from Harbor (up to ${PULL_T}s)"
k -n "$NS" apply -f - >/dev/null 2>&1 <<EOF || stop "cannot create pod"
apiVersion: v1
kind: Pod
metadata: {name: $POD}
spec:
  imagePullSecrets: [{name: $SECRET}]
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: c
    image: $TEST_IMAGE
    command: [sleep, "900"]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
    resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {cpu: 200m, memory: 64Mi}}
EOF
end=$((SECONDS + PULL_T)); phase=""
while [ $SECONDS -lt $end ]; do
  phase=$(k -n "$NS" get pod "$POD" -o jsonpath='{.status.phase}' 2>/dev/null)
  [ "$phase" = Running ] && break; sleep 3
done
if [ "$phase" != Running ]; then
  why=$(k -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}: {.status.containerStatuses[0].state.waiting.message}' 2>/dev/null)
  ev=$(k -n "$NS" get events --field-selector involvedObject.name="$POD" -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | tail -3)
  stop "pod not Running (phase: ${phase:-unknown}) ${why}${ev:+
$ev}"
fi
ok "image pulled from Harbor with the pull secret"

echo "== Outbound access from a pod (${T}s each)"
x() { timeout "$T" kubectl --kubeconfig "$KC" -n "$NS" exec "$POD" -- "$@" 2>/dev/null; }
https_ok() { c=$(x curl -s -o /dev/null -m "$((T-2))" ${2:-} -w '%{http_code}' "$1"); [ -n "$c" ] && [ "$c" != 000 ]; }
x nslookup github.com >/dev/null && ok "DNS lookup" || bad "DNS lookup of github.com failed"
for u in https://raw.githubusercontent.com/ https://maps.googleapis.com/ https://acme-v02.api.letsencrypt.org/directory; do
  https_ok "$u" && ok "$u" || bad "$u unreachable"
done
if [ -n "$SMTP_HOST" ]; then
  x nc -z -w "$((T-2))" "$SMTP_HOST" "${SMTP_PORT:-587}" && ok "SMTP $SMTP_HOST:${SMTP_PORT:-587}" || bad "SMTP $SMTP_HOST:${SMTP_PORT:-587} unreachable"
else opt "SMTP host not found in global-values.yaml (set SMTP_HOST)"; fi
[ -n "${SMS_URL:-}" ] && { https_ok "$SMS_URL" && ok "SMS $SMS_URL" || bad "SMS $SMS_URL unreachable"; } || opt "SMS provider not checked (set SMS_URL)"
[ -n "${PG_HOST:-}" ] && { x nc -z -w "$((T-2))" "$PG_HOST" "${PG_PORT:-5432}" && ok "Postgres $PG_HOST:${PG_PORT:-5432}" || bad "Postgres $PG_HOST:${PG_PORT:-5432} unreachable"; } || opt "Postgres not checked (set PG_HOST)"
[ -n "${PUBLIC_HOST:-}" ] && { https_ok "https://$PUBLIC_HOST/" -k && ok "hairpin $PUBLIC_HOST" || bad "hairpin $PUBLIC_HOST unreachable from a pod"; } || opt "hairpin not checked (set PUBLIC_HOST)"

summary
