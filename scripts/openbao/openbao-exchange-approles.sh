#!/usr/bin/env bash
#
# AppRole logins for the exchange, each limited to this exchange's own keyset:
# the adapter and the handshake toolbox read it, exchange-keygen may create it
# (never overwrite it). The role and secret ids go into Kubernetes Secrets in
# the exchange namespace, which the adapter, the front door's toolbox and the
# keygen Job read. R1.7 W5, after
# exchange-adapter deploy/exchange/vault/init.sh, without its dev-mode fixed
# secret ids.
#
#   BAO_TOKEN=<admin token> ./scripts/openbao/openbao-exchange-approles.sh \
#       --exchange-id exchange.example.org [--rotate] [--bound-cidrs 10.0.0.0/16,...]
#
# --bound-cidrs limits where the secret ids may log in from (the cluster's pod
# CIDRs); without it they work from anywhere that reaches OpenBao.
#
# The three policies come from openbao-configure.sh --exchange-id (root token);
# this script only checks they are there for this exchange id. Needs a token
# that may write the three AppRoles: from openbao-login.sh --role exchange-admin,
# or the root token. Safe to re-run: roles are rewritten, and a Secret that
# already exists for the same exchange id keeps its credentials unless
# --rotate is given. A rotation revokes the secret id it replaces.
#
# Needs kubectl pointed at the cluster, and jq.
set -euo pipefail

exchange_id=""
namespace="openbao"
pod="openbao-0"
exchange_ns="exchange"
rotate=false
bound_cidrs=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --exchange-id) exchange_id="$2"; shift 2 ;;
    --namespace) namespace="$2"; shift 2 ;;
    --pod) pod="$2"; shift 2 ;;
    --exchange-namespace) exchange_ns="$2"; shift 2 ;;
    --rotate) rotate=true; shift ;;
    --bound-cidrs) bound_cidrs="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$exchange_id" ]] || { echo "--exchange-id is required" >&2; exit 2; }
[[ "$exchange_id" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "--exchange-id must be a DNS name: $exchange_id" >&2; exit 2; }
[[ -n "${BAO_TOKEN:-}" ]] || { echo "set BAO_TOKEN (openbao-login.sh --role exchange-admin, or the root token)" >&2; exit 2; }

# Same stdin-token helpers as openbao-configure.sh: the token never reaches argv.
_bao_exec() {
  kubectl -n "$namespace" exec -i "$pod" -c openbao -- \
    sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' bao "$@"
}
bao() { printf '%s\n' "$BAO_TOKEN" | _bao_exec "$@"; }
bao_in() { { printf '%s\n' "$BAO_TOKEN"; cat; } | _bao_exec "$@"; }

adapter_role="exchange-adapter"
keygen_role="exchange-keygen"
toolbox_role="exchange-toolbox"
cidr_args=()
[[ -z "$bound_cidrs" ]] || cidr_args=(secret_id_bound_cidrs="$bound_cidrs" token_bound_cidrs="$bound_cidrs")

if ! bao auth list -format=json | jq -e '."approle/"' >/dev/null; then
  echo "==> enabling approle auth"
  bao auth enable approle >/dev/null
fi

for r in "$adapter_role" "$keygen_role" "$toolbox_role"; do
  if ! bao policy read "$r" 2>/dev/null | grep -qF "secret/data/keys/${exchange_id}\""; then
    echo "policy $r is missing or not for $exchange_id: run openbao-configure.sh --exchange-id $exchange_id with the root token first" >&2
    exit 1
  fi
done

echo "==> writing roles $adapter_role, $toolbox_role (read secret/data/keys/$exchange_id) and $keygen_role (create it)"
bao write "auth/approle/role/$adapter_role" token_policies="$adapter_role" \
  token_ttl=5m token_max_ttl=15m ${cidr_args[@]+"${cidr_args[@]}"} >/dev/null
bao write "auth/approle/role/$keygen_role" token_policies="$keygen_role" \
  token_ttl=10m token_max_ttl=10m ${cidr_args[@]+"${cidr_args[@]}"} >/dev/null
bao write "auth/approle/role/$toolbox_role" token_policies="$toolbox_role" \
  token_ttl=10m token_max_ttl=10m ${cidr_args[@]+"${cidr_args[@]}"} >/dev/null

kubectl get ns "$exchange_ns" >/dev/null 2>&1 || kubectl create ns "$exchange_ns" >/dev/null

# Writes the Secret through stdin, so neither id is ever a command argument.
write_secret() {
  local name="$1" role="$2" role_id="$3" secret_id="$4" accessor="$5"
  jq -n --arg name "$name" --arg ns "$exchange_ns" --arg id "$exchange_id" \
        --arg role "$role" --arg acc "$accessor" \
        --arg rid "$role_id" --arg sid "$secret_id" '{
    apiVersion: "v1", kind: "Secret", type: "Opaque",
    metadata: {name: $name, namespace: $ns,
               labels: {"app.kubernetes.io/part-of": "exchange"},
               annotations: {"bluedots/exchange-id": $id, "bluedots/approle": $role,
                             "bluedots/secret-id-accessor": $acc}},
    stringData: {VAULT_ROLE_ID: $rid, VAULT_SECRET_ID: $sid}}' |
    kubectl apply -f - >/dev/null
}

# One Secret per role. Kept as is when it already holds credentials for this
# exchange id, unless --rotate.
ensure_credentials() {
  local name="$1" role="$2" current old_accessor old_role role_id issued secret_id accessor
  current="$(kubectl -n "$exchange_ns" get secret "$name" -o jsonpath='{.metadata.annotations.bluedots/exchange-id}' 2>/dev/null || true)"
  if [[ "$current" == "$exchange_id" && "$rotate" != true ]]; then
    echo "    $name: present for $exchange_id, kept"
    return 0
  fi
  old_accessor="$(kubectl -n "$exchange_ns" get secret "$name" -o jsonpath='{.metadata.annotations.bluedots/secret-id-accessor}' 2>/dev/null || true)"
  old_role="$(kubectl -n "$exchange_ns" get secret "$name" -o jsonpath='{.metadata.annotations.bluedots/approle}' 2>/dev/null || true)"
  role_id="$(bao read -format=json "auth/approle/role/$role/role-id" | jq -r .data.role_id)"
  issued="$(bao write -format=json -f "auth/approle/role/$role/secret-id")"
  secret_id="$(jq -r .data.secret_id <<<"$issued")"
  accessor="$(jq -r .data.secret_id_accessor <<<"$issued")"
  write_secret "$name" "$role" "$role_id" "$secret_id" "$accessor"
  echo "    $name: new secret id written"
  if [[ -n "$old_accessor" && "$old_accessor" != "$accessor" ]]; then
    # The old id stops working only after the Secret holds the new one.
    # Under the role it was issued from: the adapter role was once named <id>-adapter.
    bao write "auth/approle/role/${old_role:-$role}/secret-id-accessor/destroy" \
      secret_id_accessor="$old_accessor" >/dev/null 2>&1 &&
      echo "    $name: previous secret id revoked" ||
      echo "    $name: previous secret id not revoked (already gone, or role ${old_role:-$role} is outside this token; revoke it with the root token)"
  fi
}

echo "==> credentials in namespace $exchange_ns"
ensure_credentials exchange-adapter-vault "$adapter_role"
ensure_credentials exchange-keygen-vault "$keygen_role"
ensure_credentials exchange-toolbox-vault "$toolbox_role"

echo "done. Pods pick up rotated credentials on restart:"
echo "  kubectl -n $exchange_ns rollout restart deploy/exchange-adapter deploy/exchange-frontdoor"
