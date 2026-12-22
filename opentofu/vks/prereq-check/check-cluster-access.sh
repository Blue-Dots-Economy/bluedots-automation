#!/usr/bin/env bash
# Read-only check of the VKS cluster prerequisites in vks-prerequsites.md; every check is capped at 15s.
# Usage: check-cluster-access.sh [kubeconfig]   (default: $KUBECONFIG, else the first ~/*.conf)
T=15; pass=0; fail=0; warn=0
ok()  { printf 'PASS  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL  %s\n' "$1"; fail=$((fail+1)); }
opt() { printf 'WARN  %s\n' "$1"; warn=$((warn+1)); }
KC="${1:-${KUBECONFIG:-$(ls "$HOME"/*.conf 2>/dev/null | head -1)}}"
[ -n "$KC" ] && [ -f "$KC" ] || { echo "FAIL  no kubeconfig found (pass one as an argument)"; exit 1; }
k() { timeout "$T" kubectl --kubeconfig "$KC" --request-timeout="${T}s" "$@"; }
echo "kubeconfig: $KC"

echo "== Access"
k get nodes >/dev/null 2>&1 && ok "cluster reachable" || { bad "cluster not reachable"; printf '\n0 passed, 1 failed\n'; exit 1; }
[ "$(k auth can-i create namespace 2>/dev/null)" = yes ] && ok "can create namespaces" || bad "cannot create namespaces"
[ "$(k auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] && ok "cluster-admin" || bad "not cluster-admin"
[ "$(k auth can-i create customresourcedefinitions 2>/dev/null)" = yes ] && ok "can create CRDs" || bad "cannot create CRDs"

echo "== Platform"
n=$(k get nodes --no-headers 2>/dev/null | grep -cw Ready); t=$(k get nodes --no-headers 2>/dev/null | wc -l)
[ "$n" -gt 0 ] && [ "$n" = "$t" ] && ok "nodes Ready: $n/$t" || bad "nodes Ready: $n/$t"
k get crd gateways.networking.istio.io >/dev/null 2>&1 && ok "Istio installed" || bad "Istio CRDs not found"

echo "== Info"
echo "pod CIDRs: $(k get nodes -o jsonpath='{.items[*].spec.podCIDR}' 2>/dev/null)"

printf '\n%d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"
[ "$fail" -eq 0 ]
