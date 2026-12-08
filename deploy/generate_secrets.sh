#!/bin/bash
# Fills the empty generated secrets in secrets.yaml with openssl; never replaces a value that is already set.
# Run from the instance folder before ../provision_infra.sh: cd deploy/<instance> && ../generate_secrets.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTANCE_DIR="$(cd "${INSTANCE_DIR:-$PWD}" && pwd)"
SECRETS="$INSTANCE_DIR/secrets.yaml"
[[ -f "$INSTANCE_DIR/global-values.yaml" ]] || { echo "ERROR: no global-values.yaml in $INSTANCE_DIR; run this from deploy/<instance>" >&2; exit 1; }
command -v openssl >/dev/null || { echo "ERROR: openssl not installed" >&2; exit 1; }

# path  format (hex:<bytes> | alnum:<length> | base64:<bytes>)
GENERATED="
global.secrets.postgres.adminPassword hex:16
global.secrets.postgres.signalsPassword hex:16
global.secrets.postgres.aggregatorPassword hex:16
global.secrets.postgres.keycloakPassword hex:24
global.secrets.postgres.campaignManagerPassword hex:16
global.secrets.postgres.aggregatorExportRoPassword hex:16
global.secrets.postgres.campaignManagerSignalsRoPassword hex:16
global.secrets.redis.password hex:16
global.secrets.keycloak.bootstrapAdminPassword hex:16
global.secrets.keycloak.adminClientSecret hex:32
global.secrets.keycloak.oidcClientSecret hex:32
global.secrets.keycloak.signalsApiClientSecret hex:32
global.secrets.keycloak.signalsSearchClientSecret hex:32
global.secrets.keycloak.signalstackClientSecret hex:32
global.secrets.keycloak.voiceDpgSignalsSecret hex:32
global.secrets.keycloak.campaignManagerClientSecret hex:32
global.secrets.notification.dpgApiClientSecret hex:32
global.secrets.notification.keycloakSecret hex:32
global.secrets.apiKeys.signalstackAdmin alnum:48
global.secrets.apiKeys.signalsSearch alnum:48
global.secrets.apiKeys.rayaVoiceBot alnum:48
global.secrets.signals.authSecret hex:32
global.secrets.signals.piiKey base64:32
global.secrets.signals.instanceSharedSecret hex:32
global.secrets.aggregator.approvalTokenSecret hex:32
global.secrets.aggregator.sessionKey hex:32
global.secrets.campaignManager.sessionSecret hex:32
global.secrets.campaignManager.cronSecret hex:32
prometheus.grafana.adminPassword alnum:16
"

function generate() {
    local kind="${1%%:*}" n="${1#*:}" s=""
    case "$kind" in
        hex) openssl rand -hex "$n" ;;
        base64) openssl rand -base64 "$n" ;;
        alnum) while (( ${#s} < n )); do s+=$(openssl rand -base64 96 | tr -dc 'A-Za-z0-9'); done; echo "${s:0:n}" ;;
    esac
}

umask 077
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

encrypted=""
if [[ ! -f "$SECRETS" ]]; then
    cp "$REPO_ROOT/deploy/template/secrets.yaml" "$WORK/plain.yaml"
    echo "Created secrets.yaml from the template."
elif grep -q '^sops:' "$SECRETS"; then
    encrypted=1
    sops decrypt "$SECRETS" > "$WORK/plain.yaml"
else
    cp "$SECRETS" "$WORK/plain.yaml"
fi

while read -r path fmt; do
    [[ -n "$path" ]] && printf '%s\t%s\n' "$path" "$(generate "$fmt")"
done <<<"$GENERATED" > "$WORK/values.tsv"

# Walk the YAML by indentation; replace "" on a listed path. Records the filled paths, never the values.
awk -v filled="$WORK/filled" -v present="$WORK/present" '
    FNR == NR { split($0, kv, "\t"); val[kv[1]] = kv[2]; next }
    {
        if (match($0, /^ *[A-Za-z0-9_]+:/)) {
            end = RLENGTH; ind = match($0, /[^ ]/) - 1
            key = substr($0, ind + 1, end - ind - 1)
            while (depth > 0 && indent[depth] >= ind) depth--
            depth++; indent[depth] = ind; name[depth] = key
            path = name[1]; for (i = 2; i <= depth; i++) path = path "." name[i]
            if (path in val) {
                print path > present
                if ($0 ~ /^ *[A-Za-z0-9_]+:[ \t]*""[ \t]*(#.*)?$/) { sub(/""/, "\"" val[path] "\""); print path > filled }
            }
        }
        print
    }' "$WORK/values.tsv" "$WORK/plain.yaml" > "$WORK/new.yaml"
touch "$WORK/filled" "$WORK/present"

missing=$(cut -f1 "$WORK/values.tsv" | grep -vxF -f "$WORK/present" || true)
[[ -z "$missing" ]] || { echo "WARNING: keys missing in secrets.yaml (copy them from deploy/template/secrets.yaml, then re-run):"; sed 's/^/  /' <<<"$missing"; }

if [[ ! -s "$WORK/filled" && -f "$SECRETS" ]]; then
    echo "Nothing to fill; secrets.yaml unchanged."
    exit 0
fi
sed 's/^/Generated: /' "$WORK/filled"

if [[ -n "$encrypted" || -f "$INSTANCE_DIR/.sops.yaml" || -n "${SOPS_AGE_RECIPIENTS:-}" ]]; then
    (cd "$INSTANCE_DIR" && sops encrypt --filename-override "$SECRETS" --input-type yaml --output-type yaml "$WORK/new.yaml") > "$WORK/enc.yaml"
    mv "$WORK/enc.yaml" "$SECRETS"
    echo "secrets.yaml written (SOPS-encrypted)."
else
    mv "$WORK/new.yaml" "$SECRETS"
    echo "WARNING: secrets.yaml written UNENCRYPTED (no .sops.yaml or SOPS_AGE_RECIPIENTS); encrypt it before committing: sops encrypt -i secrets.yaml"
fi
