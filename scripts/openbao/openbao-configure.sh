#!/usr/bin/env bash
#
# One-time setup of a freshly installed OpenBao, so External Secrets Operator
# can read from it. Safe to re-run: every step checks before it acts.
#
#   ./scripts/openbao/openbao-configure.sh --env dev [--init-out ~/openbao-dev-init.json] \
#       [--exchange-id exchange.example.org]
#
# What it does, in order:
#   1. Initialises OpenBao if it is not yet. With the static seal there are no
#      unseal keys, but init still returns RECOVERY keys and the ROOT token.
#      They are written to --init-out (0600) and printed nowhere else. Move that
#      file into the password manager and delete it -- it is the master key to
#      every credential in the store.
#   2. Mounts KV v2 at secret/.
#   3. Enables Kubernetes auth, checking tokens against this cluster's API.
#   4. Writes policy bluedots-<env>-read: read on secret/data/bluedots/<env>/* and nothing
#      else.
#   5. Creates role external-secrets, bound to the ServiceAccount the store
#      logs in as (external-secrets in --eso-namespace), with that policy.
#   6. Writes policy snapshot (read on sys/storage/raft/snapshot, nothing
#      else) and role snapshot, bound to the chart's snapshot-agent
#      ServiceAccount, for the backup CronJob.
#   7. Writes policy bluedots-<env>-write (read and write on secret/bluedots/<env>/*)
#      and role bluedots-<env>-operator, bound to ServiceAccount openbao-operator
#      in this namespace, which it creates. That is how people write secrets
#      after init (scripts/openbao/openbao-login.sh), so the root token is left for
#      break-glass only.
#   8. With --exchange-id: enables AppRole auth, writes the policies
#      exchange-adapter, exchange-toolbox (read secret/data/keys/<id>) and
#      exchange-keygen (create it), and policy exchange-admin with role
#      bluedots-<env>-exchange-admin on the same ServiceAccount: it may manage
#      only those three AppRoles, each pinned to its own policy, so
#      openbao-exchange-approles.sh needs no root token.
#
# Needs kubectl pointed at the cluster, and jq.
set -euo pipefail

env=""
namespace="openbao"
pod="openbao-0"
init_out=""
eso_sa="external-secrets"
eso_ns="external-secrets"
snapshot_sa="openbao-snapshot"
operator_sa="openbao-operator"
exchange_id=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) env="$2"; shift 2 ;;
    --namespace) namespace="$2"; shift 2 ;;
    --pod) pod="$2"; shift 2 ;;
    --init-out) init_out="$2"; shift 2 ;;
    --eso-sa) eso_sa="$2"; shift 2 ;;
    --eso-namespace) eso_ns="$2"; shift 2 ;;
    --snapshot-sa) snapshot_sa="$2"; shift 2 ;;
    --operator-sa) operator_sa="$2"; shift 2 ;;
    --exchange-id) exchange_id="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$env" ]] || { echo "--env is required (the instance folder name under deploy/)" >&2; exit 2; }
[[ -z "$exchange_id" || "$exchange_id" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "--exchange-id must be a DNS name: $exchange_id" >&2; exit 2; }

# The token goes over stdin, never argv: exec arguments are part of the request
# URL, so they reach the API server audit log.
# bao_in is for commands that also read stdin (`policy write -`); the token is
# the first line, the rest is passed through.
_bao_exec() {
  kubectl -n "$namespace" exec -i "$pod" -c openbao -- \
    sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' bao "$@"
}
bao() { printf '%s\n' "${BAO_TOKEN:-}" | _bao_exec "$@"; }
bao_in() { { printf '%s\n' "${BAO_TOKEN:-}"; cat; } | _bao_exec "$@"; }

# --- 1. init -----------------------------------------------------------------
# `bao status` exits non-zero while sealed or uninitialised, but still prints
# JSON. No JSON at all means OpenBao was never reached -- the pod is not running
# yet (likely straight after `helm install`), or kubectl points elsewhere --
# and that must not be read as "not initialised". Retry briefly, then stop.
initialized=""
for _ in $(seq 1 30); do
  initialized="$(bao status -format=json 2>/dev/null | jq -r .initialized 2>/dev/null || true)"
  [[ "$initialized" == "true" || "$initialized" == "false" ]] && break
  sleep 2
done
if [[ "$initialized" != "true" && "$initialized" != "false" ]]; then
  echo "could not reach OpenBao in pod $namespace/$pod -- is it running, and is kubectl pointed at the right cluster?" >&2
  exit 1
fi

if [[ "$initialized" == "false" ]]; then
  [[ -n "$init_out" ]] || { echo "OpenBao is not initialised; pass --init-out <file> to receive the root token and recovery keys" >&2; exit 2; }
  [[ ! -e "$init_out" ]] || { echo "$init_out already exists; refusing to overwrite what may be the only copy of a root token" >&2; exit 2; }
  echo "==> initialising OpenBao"
  # Into a temp file, moved into place only on success: a failed init must not
  # leave an empty $init_out that every re-run then refuses to overwrite.
  partial="${init_out}.partial.$$"
  trap 'rm -f "$partial"' EXIT
  if ! (umask 077; bao operator init -format=json > "$partial"); then
    echo "bao operator init failed; nothing was written to $init_out" >&2
    exit 1
  fi
  mv "$partial" "$init_out"
  trap - EXIT
  echo "    root token and recovery keys written to $init_out -- move them off this machine"
fi

if [[ -z "${BAO_TOKEN:-}" ]]; then
  [[ -n "$init_out" && -f "$init_out" ]] || { echo "set BAO_TOKEN, or pass --init-out pointing at the init output" >&2; exit 2; }
  # `// empty`: a file with no root_token (partial, older format) would
  # otherwise yield the string "null" and fail later as permission denied.
  BAO_TOKEN="$(jq -r '.root_token // empty' "$init_out")"
  [[ -n "$BAO_TOKEN" ]] || { echo "$init_out has no root_token; set BAO_TOKEN instead" >&2; exit 2; }
fi
export BAO_TOKEN

# The seal is static, so it should unseal on its own. Wait for it rather than
# failing on the first check straight after init.
for _ in $(seq 1 30); do
  [[ "$(bao status -format=json 2>/dev/null | jq -r .sealed)" == "false" ]] && break
  sleep 2
done
[[ "$(bao status -format=json 2>/dev/null | jq -r .sealed)" == "false" ]] || { echo "OpenBao is still sealed -- check the unseal key Secret is mounted" >&2; exit 1; }

# --- 2. KV v2 ----------------------------------------------------------------
if ! bao secrets list -format=json | jq -e '."secret/"' >/dev/null; then
  echo "==> mounting kv-v2 at secret/"
  bao secrets enable -path=secret kv-v2
fi

# --- 3. Kubernetes auth ------------------------------------------------------
if ! bao auth list -format=json | jq -e '."kubernetes/"' >/dev/null; then
  echo "==> enabling kubernetes auth"
  bao auth enable kubernetes
fi
# Inside the pod, OpenBao uses its own ServiceAccount token to call TokenReview,
# which is what the chart's authDelegator binding allows.
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443" >/dev/null

# --- 4. policy ---------------------------------------------------------------
policy="bluedots-${env}-read"
echo "==> writing policy $policy"
bao_in policy write "$policy" - <<EOF
path "secret/data/bluedots/${env}/*" {
  capabilities = ["read"]
}
EOF

# --- 5. role -----------------------------------------------------------------
echo "==> writing role external-secrets"
# ESO 0.10 requests its token with only the store's audiences; the store sets
# none, so the token carries the API server's default audience.
bao write auth/kubernetes/role/external-secrets \
  bound_service_account_names="$eso_sa" \
  bound_service_account_namespaces="$eso_ns" \
  audience="https://kubernetes.default.svc" \
  token_policies="$policy" \
  token_ttl=1h >/dev/null

# --- 6. snapshot role --------------------------------------------------------
# For the chart's snapshotAgent CronJob. Created whether or not the CronJob is
# enabled yet, so turning backups on is only a values change. A snapshot is the
# whole store (encrypted by the seal), so this grants read on that one endpoint.
echo "==> writing policy and role snapshot"
bao_in policy write snapshot - <<EOF
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
EOF
bao write auth/kubernetes/role/snapshot \
  bound_service_account_names="$snapshot_sa" \
  bound_service_account_namespaces="$namespace" \
  token_policies=snapshot \
  token_ttl=10m >/dev/null

# --- 7. operator role --------------------------------------------------------
# Write access for people, without the root token. Logging in takes a token for
# the openbao-operator ServiceAccount, and minting one (`kubectl create token`)
# takes create on serviceaccounts/token in this namespace -- which only the
# admin access level has. The EKS audit log records who minted it, and the
# OpenBao token it buys lasts 15 minutes.
echo "==> writing policy bluedots-${env}-write and role bluedots-${env}-operator"
bao_in policy write "bluedots-${env}-write" - <<EOF
path "secret/data/bluedots/${env}/*" {
  capabilities = ["create", "update", "read"]
}
path "secret/metadata/bluedots/${env}/*" {
  capabilities = ["read", "list"]
}
EOF
kubectl -n "$namespace" create serviceaccount "$operator_sa" --dry-run=client -o yaml |
  kubectl apply -f - >/dev/null
bao write "auth/kubernetes/role/bluedots-${env}-operator" \
  bound_service_account_names="$operator_sa" \
  bound_service_account_namespaces="$namespace" \
  token_policies="bluedots-${env}-write" \
  token_ttl=15m \
  token_max_ttl=15m >/dev/null

# --- 8. exchange policies and the exchange-admin role ------------------------
# The policies are written here, with the root token, so exchange-admin never
# writes one: a role that could write policies could grant itself anything.
# exchange-admin only manages the three named AppRoles, each pinned to its own
# policy, and issues their secret ids (openbao-exchange-approles.sh).
if [[ -n "$exchange_id" ]]; then
  if ! bao auth list -format=json | jq -e '."approle/"' >/dev/null; then
    echo "==> enabling approle auth"
    bao auth enable approle >/dev/null
  fi
  echo "==> writing policies exchange-adapter, exchange-keygen, exchange-toolbox (secret/data/keys/$exchange_id)"
  for p in exchange-adapter exchange-toolbox; do
    bao_in policy write "$p" - <<EOF
path "secret/data/keys/${exchange_id}" {
  capabilities = ["read"]
}
EOF
  done
  # create without update: a keyset that exists cannot be overwritten.
  bao_in policy write exchange-keygen - <<EOF
path "secret/data/keys/${exchange_id}" {
  capabilities = ["create", "read"]
}
EOF
  echo "==> writing policy exchange-admin and role bluedots-${env}-exchange-admin"
  {
    printf 'path "sys/auth" {\n  capabilities = ["read"]\n}\n'
    for r in exchange-adapter exchange-keygen exchange-toolbox; do
      # "policies" is the old alias of token_policies, so it is denied outright.
      cat <<EOF
path "sys/policies/acl/$r" {
  capabilities = ["read"]
}
path "auth/approle/role/$r" {
  capabilities = ["create", "update", "read"]
  allowed_parameters = {
    "token_policies" = ["$r"]
    "*" = []
  }
  denied_parameters = {
    "policies" = []
  }
}
path "auth/approle/role/$r/role-id" {
  capabilities = ["read"]
}
path "auth/approle/role/$r/secret-id" {
  capabilities = ["update"]
}
path "auth/approle/role/$r/secret-id-accessor/destroy" {
  capabilities = ["update"]
}
EOF
    done
  } | bao_in policy write exchange-admin -
  bao write "auth/kubernetes/role/bluedots-${env}-exchange-admin" \
    bound_service_account_names="$operator_sa" \
    bound_service_account_namespaces="$namespace" \
    token_policies=exchange-admin \
    token_ttl=10m \
    token_max_ttl=10m >/dev/null
else
  echo "==> no --exchange-id: exchange policies and exchange-admin skipped"
fi

echo "done. For writes after this, use a short-lived operator token, not the root token:"
echo "  export BAO_TOKEN=\"\$(./scripts/openbao/openbao-login.sh --env ${env})\""
