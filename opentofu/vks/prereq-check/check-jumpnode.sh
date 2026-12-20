#!/usr/bin/env bash
# Checks the jump node tools and outbound hosts from vks-prerequsites.md; every check is capped at 15s.
# Harbor host comes from IMAGE_REGISTRY in the active env.sh; HARBOR_HOST overrides it.
VKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_DIR="${ENV_DIR:-$VKS_DIR/$(cat "$VKS_DIR/.active-env" 2>/dev/null || echo dev-cluster)}"
[ -f "$ENV_DIR/env.sh" ] && source "$ENV_DIR/env.sh"
HARBOR_HOST="${HARBOR_HOST:-${IMAGE_REGISTRY%%/*}}"
T=15; pass=0; fail=0; warn=0
ok()   { printf 'PASS  %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf 'FAIL  %s\n' "$1"; fail=$((fail+1)); }
opt()  { printf 'WARN  %s\n' "$1"; warn=$((warn+1)); }
run()  { timeout "$T" "$@" >/dev/null 2>&1; }

echo "== Tools"
for c in kubectl helm docker git psql curl; do
  case $c in kubectl) a="version --client";; helm) a="version --short";; docker) a="version";; *) a="--version";; esac
  run $c $a && ok "$c" || bad "$c missing, not runnable by this user, or timed out"
done
for c in python3 jq; do run $c --version && ok "$c" || opt "$c not available (optional)"; done

echo "== Outbound internet"
chk_host() { code=$(timeout "$T" curl -s -o /dev/null -m "$T" -w '%{http_code}' "https://$1/" 2>/dev/null); [ -n "$code" ] && [ "$code" != 000 ]; }
for h in github.com raw.githubusercontent.com api.github.com ghcr.io docker.io; do
  chk_host "$h" && ok "$h" || bad "$h unreachable (blocked or timed out)"
done
if [ -n "$HARBOR_HOST" ]; then chk_host "$HARBOR_HOST" && ok "Harbor $HARBOR_HOST" || bad "Harbor $HARBOR_HOST unreachable"
else opt "Harbor not checked (set IMAGE_REGISTRY in env.sh)"; fi

printf '\n%d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"
[ "$fail" -eq 0 ]
