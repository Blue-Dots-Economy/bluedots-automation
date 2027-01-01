#!/bin/bash
# Fills the empty generated secrets in secrets.yaml with openssl; never replaces a value that is already set.
# Needs INSTANCE_DIR (the instance folder); run before deploy/provision_infra.sh: export INSTANCE_DIR=deploy/<instance>; deploy/generate_secrets.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -n "${INSTANCE_DIR:-}" ]] || { echo "ERROR: INSTANCE_DIR is not set; export INSTANCE_DIR=deploy/<instance>" >&2; exit 1; }
[[ -d "$INSTANCE_DIR" ]] || { echo "ERROR: INSTANCE_DIR=$INSTANCE_DIR is not a folder" >&2; exit 1; }
INSTANCE_DIR="$(cd "$INSTANCE_DIR" && pwd)"
SECRETS="$INSTANCE_DIR/secrets.yaml"
[[ -f "$INSTANCE_DIR/global-values.yaml" ]] || { echo "ERROR: no global-values.yaml in $INSTANCE_DIR; INSTANCE_DIR must be an instance folder" >&2; exit 1; }
[[ "$INSTANCE_DIR" != "$REPO_ROOT/deploy/template" ]] || { echo "ERROR: deploy/template is the starting copy, not an instance; copy it to deploy/<instance>" >&2; exit 1; }
command -v openssl >/dev/null || { echo "ERROR: openssl not installed" >&2; exit 1; }

# path  format (hex:<bytes> | alnum:<length> | mixed:<length> | base64:<bytes>); mixed = alnum with upper, lower and digit (Azure Postgres)
GENERATED="
global.secrets.postgres.adminPassword mixed:24
global.secrets.postgres.signalsPassword hex:16
global.secrets.postgres.aggregatorPassword hex:16
global.secrets.postgres.keycloakPassword hex:24
global.secrets.postgres.notificationPassword hex:32
global.secrets.postgres.campaignManagerPassword hex:16
global.secrets.postgres.aggregatorExportRoPassword hex:16
global.secrets.postgres.campaignManagerSignalsRoPassword hex:16
global.secrets.postgres.registryPassword hex:24
global.secrets.redis.password hex:16
global.secrets.keycloak.bootstrapAdminPassword hex:16
global.secrets.keycloak.adminClientSecret hex:32
global.secrets.keycloak.oidcClientSecret hex:32
global.secrets.keycloak.signalsApiClientSecret hex:32
global.secrets.keycloak.signalsSearchClientSecret hex:32
global.secrets.keycloak.signalstackClientSecret hex:32
global.secrets.keycloak.voiceDpgSignalsSecret hex:32
global.secrets.keycloak.campaignManagerClientSecret hex:32
global.secrets.keycloak.aggregatorNotifySecret hex:32
global.secrets.notification.dpgApiClientSecret hex:32
global.secrets.notification.keycloakSecret hex:32
global.secrets.notification.adminSecret hex:32
global.secrets.notification.recipientHashKey hex:32
global.secrets.apiKeys.signalstackAdmin alnum:48
global.secrets.apiKeys.signalsSearch alnum:48
global.secrets.apiKeys.rayaVoiceBot alnum:48
global.secrets.apiKeys.exchangeAdapter alnum:48
global.secrets.signals.authSecret hex:32
global.secrets.signals.piiKey base64:32
global.secrets.signals.verificationHashKey base64:32
global.secrets.signals.instanceSharedSecret hex:32
global.secrets.aggregator.approvalTokenSecret hex:32
global.secrets.aggregator.sessionKey hex:32
global.secrets.campaignManager.sessionSecret hex:32
global.secrets.campaignManager.cronSecret hex:32
prometheus.grafana.adminPassword alnum:16
credentials.minioRootPassword hex:16
"

function generate() {
    local kind="${1%%:*}" n="${1#*:}" s=""
    case "$kind" in
        hex) openssl rand -hex "$n" ;;
        base64) openssl rand -base64 "$n" ;;
        alnum) local i; for i in 1 2 3 4 5 6 7 8; do (( ${#s} < n )) || break; s+=$(openssl rand -base64 96 | tr -dc 'A-Za-z0-9') || return 1; done
               (( ${#s} >= n )) && echo "${s:0:n}" ;;
        mixed) local i; for i in 1 2 3 4 5 6 7 8; do s=$(generate "alnum:$n") || return 1
               [[ "$s" =~ [A-Z] && "$s" =~ [a-z] && "$s" =~ [0-9] ]] && { echo "$s"; return 0; }; done; return 1 ;;
    esac
}

umask 077
created=""
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

if [[ ! -f "$SECRETS" ]]; then
    cp "$REPO_ROOT/deploy/template/secrets.yaml" "$WORK/plain.yaml"; created=1
else
    cp "$SECRETS" "$WORK/plain.yaml"
fi

# One secret for each voice bot listed under global.secrets.voiceClients.
GENERATED+=$(awk '
    match($0, /^ *[A-Za-z0-9_-]+:/) {
        ind = match($0, /[^ ]/) - 1; key = substr($0, ind + 1, index($0, ":") - ind - 1)
        if (inside && ind <= at) inside = 0
        if (inside) print "global.secrets.voiceClients." key " hex:32"
        if (key == "voiceClients") { inside = 1; at = ind }
    }' "$WORK/plain.yaml")

# The exchange layer's two keys only while the exchange is on: the adapter key also creates a signals service user.
exchange_on=false
grep -Eq '^_exchange_enabled:[[:space:]]*&exchange_enabled[[:space:]]+true([[:space:]]|$)' "$INSTANCE_DIR/global-values.yaml" && exchange_on=true
while read -r path fmt; do
    [[ -n "$path" ]] || continue
    [[ "$exchange_on" == true || ! "$path" =~ ^global\.secrets\.(postgres\.registryPassword|apiKeys\.exchangeAdapter)$ ]] || continue
    v=$(generate "$fmt") && [[ -n "$v" ]] || { echo "ERROR: could not generate $path ($fmt)" >&2; exit 1; }
    printf '%s\t%s\n' "$path" "$v"
done <<<"$GENERATED" > "$WORK/values.tsv"

# Walk the YAML by indentation; fill an empty value ("", '', ~, null or none) on a listed path. Records the filled paths, never the values.
awk -v filled="$WORK/filled" -v present="$WORK/present" '
    FNR == NR { split($0, kv, "\t"); val[kv[1]] = kv[2]; next }
    {
        cr = sub(/\r$/, "")
        if (match($0, /^ *[A-Za-z0-9_-]+:/)) {
            end = RLENGTH; ind = match($0, /[^ ]/) - 1
            key = substr($0, ind + 1, end - ind - 1)
            while (depth > 0 && indent[depth] >= ind) depth--
            depth++; indent[depth] = ind; name[depth] = key
            path = name[1]; for (i = 2; i <= depth; i++) path = path "." name[i]
            if (path in val) {
                print path > present
                rest = substr($0, end + 1)
                if (rest ~ /^[ \t]*(""|\047\047|~|null)?[ \t]*(#.*)?$/) {
                    match(rest, /^[ \t]*(""|\047\047|~|null)?/); tail = substr(rest, RLENGTH + 1)
                    $0 = substr($0, 1, end) " \"" val[path] "\"" (tail ~ /^#/ ? " " : "") tail
                    print path > filled
                }
            }
        }
        if (cr) $0 = $0 "\r"
        print
    }' "$WORK/values.tsv" "$WORK/plain.yaml" > "$WORK/new.yaml"
touch "$WORK/filled" "$WORK/present"

missing=$(cut -f1 "$WORK/values.tsv" | grep -vxF -f "$WORK/present" || true)

sed 's/^/Generated: /' "$WORK/filled"

if [[ -s "$WORK/filled" || ! -f "$SECRETS" ]]; then
    mv "$WORK/new.yaml" "$SECRETS"
    echo "secrets.yaml written${created:+ (created from the template)}."
else
    echo "Nothing to fill; secrets.yaml unchanged."
fi

if [[ -n "$missing" ]]; then
    echo "ERROR: keys missing in secrets.yaml (copy them from deploy/template/secrets.yaml, then re-run):" >&2
    sed 's/^/  /' <<<"$missing" >&2
    exit 1
fi
