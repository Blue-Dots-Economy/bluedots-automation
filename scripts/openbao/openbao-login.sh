#!/usr/bin/env bash
#
# Prints a short-lived OpenBao token with write on secret/bluedots/<env>/*. Use
# it instead of the root token:
#
#   export BAO_TOKEN="$(./scripts/openbao/openbao-login.sh --env dev)"
#
# --role exchange-admin logs in as bluedots-<env>-exchange-admin instead (the
# exchange AppRoles, for openbao-exchange-approles.sh).
#
# How: mints a 10-minute token for ServiceAccount openbao-operator and logs in
# with it as role bluedots-<env>-operator (both created by openbao-configure.sh).
# The OpenBao token lasts 15 minutes. Minting the ServiceAccount token needs
# the admin access level, so this is gated by the same IAM group as the rest
# of the cluster, and the EKS audit log records who ran it.
#
# The token goes to stdout only, for the caller to capture; run it bare and it
# lands in the terminal. The ServiceAccount token never touches a command line:
# it reaches `bao write` on stdin (jwt=-).
set -euo pipefail

env=""
namespace="openbao"
pod="openbao-0"
operator_sa="openbao-operator"
role="operator"

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "openbao-login: $*" >&2; exit 1; }
need_value() { [[ -n "${2:-}" && "$2" != -* ]] || die "$1 needs a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--env) need_value "$1" "${2:-}"; env="$2"; shift 2 ;;
    --namespace) need_value "$1" "${2:-}"; namespace="$2"; shift 2 ;;
    --pod) need_value "$1" "${2:-}"; pod="$2"; shift 2 ;;
    --operator-sa) need_value "$1" "${2:-}"; operator_sa="$2"; shift 2 ;;
    --role) need_value "$1" "${2:-}"; role="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

[[ -n "$env" ]] || die "--env is required (the instance folder name under deploy/)"
command -v kubectl >/dev/null || die "kubectl is not on PATH"

# stderr kept apart, so a warning can never end up in the captured token.
err="$(mktemp)"
trap 'rm -f "$err"' EXIT

if ! jwt="$(kubectl -n "$namespace" create token "$operator_sa" --duration=10m 2>"$err")"; then
  die "could not mint a token for $namespace/$operator_sa -- this needs the admin
  access level, and openbao-configure.sh must have run:
  $(cat "$err")"
fi

if ! token="$(printf '%s' "$jwt" | kubectl -n "$namespace" exec -i "$pod" -c openbao -- \
    bao write -field=token "auth/kubernetes/login" role="bluedots-${env}-${role}" jwt=- 2>"$err")"; then
  die "login as bluedots-${env}-${role} failed -- has openbao-configure.sh run since
  that role was added?
  $(cat "$err")"
fi
[[ -n "$token" ]] || die "login returned no token"
printf '%s\n' "$token"
