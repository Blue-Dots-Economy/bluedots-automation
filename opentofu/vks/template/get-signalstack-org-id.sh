#!/usr/bin/env bash
# get-signalstack-org-id.sh — fetch the signal-stack network_service org id
# from the dpg Postgres, AFTER the signals stack is deployed.
#
# This id is the aggregator's `global.signalstack.actingOrgId` (organization
# row of type 'network_service'). Required between deploy_signals and
# deploy_aggregator — skip it and aggregator login fails with
# SIGNALSTACK_ORG_NOT_REGISTERED.
#
# VKS has no RDS: Postgres is always the in-cluster Bitnami StatefulSet in
# common-services, so (unlike the AWS version of this script) there is no
# backend detection or relay fallback here — just exec into that pod.
#
# Usage:
#   ./get-signalstack-org-id.sh                 # prints the org id to stdout
#   ORG_ID=$(./get-signalstack-org-id.sh)       # capture it
#
# stdout is only ever the bare id; all progress goes to stderr, so the capture
# form above is unchanged.
#
# Overridable via env: SIGNALS_NS, CS_NS, PG_STS, PG_DB, PG_USER, PG_SECRET,
#                      PG_SECRET_KEY, ORG_TYPE, ORG_SLUG
set -euo pipefail

SIGNALS_NS="${SIGNALS_NS:-signals}"           # ns holding the dpg-postgres secret
CS_NS="${CS_NS:-common-services}"             # ns holding the shared Postgres
PG_STS="${PG_STS:-common-services-postgresql}"
PG_DB="${PG_DB:-dpg}"
PG_USER="${PG_USER:-dpg}"
PG_SECRET="${PG_SECRET:-dpg-postgres}"
PG_SECRET_KEY="${PG_SECRET_KEY:-password}"
ORG_TYPE="${ORG_TYPE:-network_service}"
# Which network_service org to return. provision_service_users.sql seeds one per
# integrating service (aggregator-dpg, signals-search-client, raya-voice-bot, …),
# ALL of type network_service and all with the same created_at — `now()` is
# transaction time and they are inserted inside one DO block. So `ORDER BY
# created_at LIMIT 1` alone is a tie with no deterministic winner: a plain
# `UPDATE organization SET ...` on any of them reorders the heap and silently
# changes the answer. Match the slug instead. aggregator-dpg is the default
# because actingOrgId is defined as the org "that represents aggregator-dpg
# itself" (helm/aggregator/values.yaml).
ORG_SLUG="${ORG_SLUG:-aggregator-dpg}"

log() { echo "$*" >&2; }

command -v kubectl >/dev/null || { log "ERROR: kubectl not installed"; exit 1; }
kubectl cluster-info >/dev/null 2>&1 || { log "ERROR: cluster unreachable; check kubeconfig"; exit 1; }

kubectl -n "$CS_NS" get "statefulset/$PG_STS" >/dev/null 2>&1 \
  || { log "ERROR: statefulset/$PG_STS not found in ns $CS_NS — is common-services deployed?"; exit 1; }

SQL="SELECT id FROM organization WHERE type='${ORG_TYPE}' AND slug='${ORG_SLUG}' ORDER BY created_at, id LIMIT 1;"

PGPW="$(kubectl -n "$SIGNALS_NS" get secret "$PG_SECRET" \
          -o jsonpath="{.data.$PG_SECRET_KEY}" 2>/dev/null | base64 -d || true)"
[[ -n "$PGPW" ]] || { log "ERROR: could not read $PG_SECRET/$PG_SECRET_KEY in ns $SIGNALS_NS"; exit 1; }

# -tA = tuples-only, unaligned (bare value). Single row expected.
ORG_ID="$(kubectl -n "$CS_NS" exec "statefulset/$PG_STS" -- \
  env PGPASSWORD="$PGPW" psql -U "$PG_USER" -d "$PG_DB" -tAc "$SQL" 2>/dev/null \
  | tr -d '[:space:]')"

if [[ -z "$ORG_ID" ]]; then
  log "ERROR: no organization with slug '${ORG_SLUG}' and type '${ORG_TYPE}' found in $PG_DB."
  log "       Is the signals stack fully deployed + migrate-job complete?"
  log "       If the slug is the problem, list what was seeded:"
  log "         SELECT slug, type FROM organization WHERE type='${ORG_TYPE}';"
  log "       and re-run with ORG_SLUG=<slug> if you need a different service org."
  exit 1
fi

echo "$ORG_ID"
