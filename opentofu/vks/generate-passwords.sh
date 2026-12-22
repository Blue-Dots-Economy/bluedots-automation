#!/bin/bash
# Fills global-secrets.yaml from TWO sources, same as opentofu's random_passwords
# + output-file modules do on AWS — no terraform, no tfstate, nothing written to
# a cloud backend:
#   1. RANDOM passwords (the MAP below) — filled ONLY when empty, so a re-run
#      never rotates one that already has a value. Keys sharing one secret get
#      the same value.
#   2. HAND-ENTERED secrets (the MAP2 below, sourced from secrets.yaml) — synced
#      on EVERY run, so editing secrets.yaml and re-running updates
#      global-secrets.yaml, exactly like `apply_tf_output_file` re-templating
#      from the same secrets.yaml on AWS. Missing secrets.yaml (or a key not yet
#      filled in it) just leaves the matching global-secrets.yaml value alone.
#
# The MAP below mirrors, path-for-path, the ALIMCO branch's own
# opentofu/aws/modules/output-file/global-secrets.yaml.tfpl +
# opentofu/aws/modules/random_passwords/{main,variables,outputs}.tf — same key
# names, same byte lengths — so this file's shape never drifts from what the
# charts here actually expect. Two keys have no tfpl equivalent: minio_access_key_id
# and minio_app_secret_key back the non-root MinIO user's static credentials
# (credentials.minioAppSecretKey / s3-export.s3.credentials.* / secrets.aws*),
# hand-patched into the AWS prod file outside its own generation pipeline — here
# they're generated like everything else.
#
# global-cloud-values.yaml is NOT touched by this script — it has no secrets, no
# random generation; fill it in by hand.
#
#   ../generate-passwords.sh [file]    # default: global-secrets.yaml in the active environment
set -euo pipefail

# This script lives at opentofu/vks/ (shared, like install.sh) — not copied
# into each environment. Which opentofu/vks/<name>/ to use resolves exactly
# like install.sh's does: explicit ENV_DIR override > opentofu/vks/.active-env
# (written by ../new-env.sh) > the hardcoded default "dev-cluster" — never
# from $(pwd), so this works the same regardless of which directory you run
# it from.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTIVE_ENV_FILE="$SCRIPT_DIR/.active-env"
if [[ -z "${ENV_DIR:-}" ]]; then
    if [[ -f "$ACTIVE_ENV_FILE" ]]; then
        ENV_DIR="$SCRIPT_DIR/$(cat "$ACTIVE_ENV_FILE")"
    else
        ENV_DIR="$SCRIPT_DIR/dev-cluster"
    fi
fi
OUT="${1:-$ENV_DIR/global-secrets.yaml}"
SECRETS_IN="${SECRETS_IN:-$ENV_DIR/secrets.yaml}"

# <yaml path> <secret> — one secret may feed several paths. Filled ONLY if empty.
MAP='
credentials.postgresAdminPassword                        postgres_admin_password
credentials.aggregatorPassword                           aggregator_postgres_password
credentials.dpgPassword                                  signals_postgres_password
credentials.signalsExportRoPassword                      signals_export_ro_password
credentials.aggregatorExportRoPassword                   aggregator_export_ro_password
credentials.keycloakPassword                             keycloak_postgres_password
credentials.redisPassword                                signals_redis_password
credentials.minioRootPassword                            minio_root_password
credentials.minioAppSecretKey                            minio_app_secret_key
credentials.postgresql.password                          signals_postgres_password
credentials.redis.password                               signals_redis_password
s3-export.s3.credentials.accessKeyId                     minio_access_key_id
s3-export.s3.credentials.secretAccessKey                 minio_app_secret_key
secrets.postgresPassword                                  aggregator_postgres_password
secrets.redisPassword                                     signals_redis_password
secrets.kcBootstrapAdminPassword                          aggregator_kc_bootstrap_admin_password
secrets.keycloakAdminClientSecret                         aggregator_keycloak_admin_client_secret
secrets.approvalTokenSecret                               aggregator_approval_token_secret
secrets.sessionKey                                        aggregator_session_key
secrets.oidcClientSecret                                  aggregator_oidc_client_secret
secrets.keycloakPostgresPassword                          keycloak_postgres_password
secrets.signalsApiSecret                                  signals_api_client_secret
secrets.signalstackClientSecret                           signalstack_client_secret
secrets.voiceDpgSignalsSecret                             voice_dpg_signals_secret
secrets.campaignManagerSecret                             campaign_manager_secret
secrets.signalstackAdminKey                               signalstack_admin_key
secrets.smsHttpSecret                                     sms_http_secret
secrets.awsAccessKeyId                                    minio_access_key_id
secrets.awsSecretAccessKey                                minio_app_secret_key
api.secrets.authSecret                                    signals_auth_secret
api.secrets.notificationSecret                            signals_notification_secret
api.secrets.data.AUTH_SECRET                              signals_auth_secret
api.secrets.data.SIGNALS_PII_KEY                          signals_pii_key
api.secrets.data.POSTGRES_PASSWORD                        signals_postgres_password
api.secrets.data.REDIS_PASSWORD                           signals_redis_password
api.secrets.data.AGGREGATOR_DPG_API_KEY                   signalstack_admin_key
api.secrets.data.NOTIFICATION_SERVICE_SECRET              signals_notification_secret
api.secrets.data.SIGNALS_SEARCH_API_KEY                   signals_search_api_key
api.secrets.data.RAYA_VOICE_BOT_API_KEY                   raya_voice_bot_api_key
api.secrets.data.INSTANCE_SHARED_SECRET                   signals_instance_shared_secret
api.secrets.data.KEYCLOAK_API_CLIENT_SECRET               signals_api_client_secret
notification-service.secrets.data.REDIS_PASSWORD          signals_redis_password
notification-service.internalSecrets.json.dpg-api-client  signals_notification_secret
notification-service.internalSecrets.json.keycloak        sms_http_secret
search.secrets.data.POSTGRES_PASSWORD                     signals_postgres_password
search.secrets.data.REDIS_PASSWORD                        signals_redis_password
'

# <yaml path> <secrets.yaml key> — one secrets.yaml key may feed several paths.
# Synced on EVERY run (overwritten with whatever secrets.yaml currently holds).
MAP2='
secrets.smtpUser                                            smtp_user
secrets.smtpPassword                                        smtp_password
secrets.rayaApiKey                                           raya_api_key
secrets.msg91AuthKey                                         msg91_auth_key
keycloak.msg91TemplateId                                     msg91_template_id
notification-service.secrets.data.SMTP_USER                  smtp_user
notification-service.secrets.data.SMTP_PASS                  smtp_password
notification-service.secrets.data.MSG91_AUTH_KEY             msg91_auth_key
notification-service.secrets.data.MSG91_TEMPLATE_ID          msg91_template_id
notification-service.secrets.data.PINNACLE_API_KEY           pinnacle_api_key
notification-service.config.SMS_LOGIN_OTP_TEMPLATE_ID        msg91_template_id
notification-service.config.PINNACLE_SENDER_ID               pinnacle_sender_id
notification-service.config.PINNACLE_DLT_ENTITY_ID           pinnacle_dlt_entity_id
notification-service.config.PINNACLE_LOGIN_OTP_TEMPLATE_ID   pinnacle_login_otp_template_id
notification-service.config.SMS_LOGIN_OTP_BODY                sms_login_otp_body
ui.runtimeConfig.VITE_GOOGLE_MAPS_API_KEY                     google_maps_api_key
api.secrets.data.GOOGLE_GEOCODING_API_KEY                     google_geocoding_api_key
web.googleMapsApiKey                                          aggregator_google_maps_api_key
'

# Same shapes as the real random_passwords module: hex/b64 = random_id .hex/.b64_std
# (bytes -> 2x hex chars, or base64), alnum = random_password (length).
spec() {
    case "$1" in
        keycloak_postgres_password|minio_root_password) echo hex 24 ;;
        postgres_admin_password|aggregator_postgres_password|signals_postgres_password|\
        signals_export_ro_password|aggregator_export_ro_password|signals_redis_password|\
        aggregator_kc_bootstrap_admin_password) echo hex 16 ;;
        signals_pii_key) echo b64 32 ;;
        signalstack_admin_key|signals_search_api_key|raya_voice_bot_api_key) echo alnum 48 ;;
        minio_access_key_id) echo alnum 20 ;;
        minio_app_secret_key) echo alnum 32 ;;
        *) echo hex 32 ;;
    esac
}

gen() { # gen hex|alnum|b64 N
    if [[ "$1" == hex ]]; then
        od -An -tx1 -N"$2" /dev/urandom | tr -d ' \n'
    elif [[ "$1" == b64 ]]; then
        head -c "$2" /dev/urandom | base64 | tr -d '\n'
    else
        (LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$2") || true
    fi
}

# Walks the YAML by indentation. mode=list prints "<path>\t<value>";
# mode=fill rewrites values from two sources and logs what changed:
#   vals   ("<path>\t<value>") — only applied when the CURRENT value is "".
#   vals2  ("<path>\t<value>") — ALWAYS applied when it differs from current
#          (hand-entered sync from secrets.yaml).
# Lines inside a block scalar (e.g. internalSecrets.json) match the single-line
# "<id>": { "secret": ... } form AND the multi-line form this file actually uses
# ("<id>": { on one line, "secret": ... on the next, jsonid remembered between them).
# Only vals (random, fill-if-empty) applies inside a block scalar — no MAP2 entry
# currently targets one.
WALK='
BEGIN { blk = -1; n = 0
        if (mode == "fill") {
          while ((getline l < vals) > 0)  { split(l, a, "\t"); v[a[1]]  = a[2] }
          while ((getline l < vals2) > 0) { split(l, a, "\t"); v2[a[1]] = a[2] }
        } }
function out(line) { if (mode == "fill") print line }
{
    line = $0
    if (line ~ /^[ \t]*($|#)/) { out(line); next }
    match(line, /^ */); ind = RLENGTH
    if (blk >= 0 && ind > blk) {
        if (match(line, /"[A-Za-z0-9_-]+": *\{ *"secret": *"[^"]*" *\}/)) {
            id = line; sub(/^[ \t]*"/, "", id); sub(/".*/, "", id); p = prefix "." id
            s = line; sub(/.*"secret": *"/, "", s); sub(/".*/, "", s)
            if (mode == "list") print p "\t" s
            else if (s == "" && (p in v)) { sub(/"secret": *""/, "\"secret\": \"" v[p] "\"", line); print p > logf }
            out(line); next
        }
        if (match(line, /"[A-Za-z0-9_-]+": *\{ *$/)) {
            id = line; sub(/^[ \t]*"/, "", id); sub(/".*/, "", id); jsonid = id
            out(line); next
        }
        if (match(line, /"secret": *"[^"]*"/)) {
            p = prefix "." jsonid
            s = line; sub(/.*"secret": *"/, "", s); sub(/".*/, "", s)
            if (mode == "list") print p "\t" s
            else if (s == "" && (p in v)) { sub(/"secret": *""/, "\"secret\": \"" v[p] "\"", line); print p > logf }
            out(line); next
        }
        out(line); next
    }
    blk = -1
    if (!match(line, /^ *[A-Za-z0-9_.-]+:/)) { out(line); next }
    key = substr(line, ind + 1); sub(/:.*/, "", key)
    rest = line; sub(/^ *[A-Za-z0-9_.-]+:[ \t]*/, "", rest)
    while (n > 0 && lvl[n] >= ind) n--
    n++; lvl[n] = ind; nm[n] = key
    p = nm[1]; for (i = 2; i <= n; i++) p = p "." nm[i]
    if (rest ~ /^[|>]/) { blk = ind; prefix = p; out(line); next }
    if (rest ~ /^"/) { val = substr(rest, 2); sub(/".*/, "", val) } else { val = rest; sub(/[ \t]+#.*/, "", val) }
    if (mode == "list") print p "\t" val
    else if (mode == "fill") {
        if (p in v2) {
            if (val != v2[p]) { sub(/: *"[^"]*"/, ": \"" v2[p] "\"", line); print p > logf2 }
        } else if (rest ~ /^""/ && (p in v)) { sub(/: *""/, ": \"" v[p] "\"", line); print p > logf }
    }
    out(line)
}'

[[ -f "$OUT" ]] || {
    echo "ERROR: $OUT not found." >&2
    echo "       ./new-env.sh $(basename "$ENV_DIR") ships it already — run that, or point OUT/\$1 elsewhere." >&2
    exit 1
}
chmod 600 "$OUT"

declare -A secret_of value
while read -r p s; do [[ -n "$p" ]] && secret_of[$p]=$s; done <<< "$MAP"

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
awk -v mode=list "$WALK" "$OUT" > "$work/current"

# Reuse a value already present for a secret, so its sibling keys stay identical.
missing=0
for p in "${!secret_of[@]}"; do
    v=$(awk -F'\t' -v p="$p" '$1 == p { print $2; exit }' "$work/current")
    grep -qF -- "$p"$'\t' "$work/current" || { echo "WARNING: $p not found in $OUT" >&2; missing=1; }
    s=${secret_of[$p]}
    [[ -n "$v" && -z "${value[$s]:-}" ]] && value[$s]=$v
done

for p in "${!secret_of[@]}"; do
    s=${secret_of[$p]}
    if [[ -z "${value[$s]:-}" ]]; then read -r kind len <<< "$(spec "$s")"; value[$s]=$(gen "$kind" "$len"); fi
    printf '%s\t%s\n' "$p" "${value[$s]}"
done > "$work/vals"

# Hand-entered secrets.yaml -> MAP2 paths. A missing secrets.yaml, or a key not
# yet filled in it, leaves the matching global-secrets.yaml value untouched.
declare -A hand
if [[ -f "$SECRETS_IN" ]]; then
    while IFS= read -r line; do
        [[ "$line" =~ ^([A-Za-z0-9_]+):[[:space:]]*\"(.*)\"[[:space:]]*$ ]] || continue
        hand["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    done < "$SECRETS_IN"
else
    echo "NOTE: $SECRETS_IN not found -- hand-entered fields (smtp/msg91/pinnacle/raya/google) left as-is." >&2
fi

declare -A secret_of2
while read -r p s; do [[ -n "$p" ]] && secret_of2[$p]=$s; done <<< "$MAP2"

: > "$work/vals2"
for p in "${!secret_of2[@]}"; do
    s=${secret_of2[$p]}
    [[ -n "${hand[$s]:-}" ]] && printf '%s\t%s\n' "$p" "${hand[$s]}" >> "$work/vals2"
done

awk -v mode=fill -v vals="$work/vals" -v vals2="$work/vals2" -v logf="$work/log" -v logf2="$work/log2" "$WALK" "$OUT" > "$work/out"
touch "$work/log" "$work/log2"
cat "$work/out" > "$OUT"   # keeps the file's 600 mode

if [[ -s "$work/log" ]]; then
    echo "Filled $(wc -l < "$work/log") empty (random) keys:"; sed 's/^/  /' "$work/log" | sort
else
    echo "Nothing to fill: every generated key already has a value."
fi
if [[ -s "$work/log2" ]]; then
    echo "Synced $(wc -l < "$work/log2") hand-entered keys from $SECRETS_IN:"; sed 's/^/  /' "$work/log2" | sort
fi
echo "Still needs filling by hand: s3-export.databaseUrl/aggDatabaseUrl (needs the"
echo "postgres host — not computed by this script), and anything still \"\" that"
echo "has no entry yet in $SECRETS_IN."
exit "$missing"
