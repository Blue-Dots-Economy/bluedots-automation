#!/bin/bash
# Fills the empty generated secrets in secrets.yaml with openssl; never replaces a value that is already set.
# Run from the instance folder before ../provision_infra.sh: cd deploy/<instance> && ../generate_secrets.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTANCE_DIR="$(cd "${INSTANCE_DIR:-$PWD}" && pwd)"
SECRETS="$INSTANCE_DIR/secrets.yaml"
[[ -f "$INSTANCE_DIR/global-values.yaml" ]] || { echo "ERROR: no global-values.yaml in $INSTANCE_DIR; run this from deploy/<instance>" >&2; exit 1; }
[[ "$INSTANCE_DIR" != "$REPO_ROOT/deploy/template" ]] || { echo "ERROR: deploy/template is the starting copy, not an instance; copy it to deploy/<instance>" >&2; exit 1; }
command -v openssl >/dev/null || { echo "ERROR: openssl not installed" >&2; exit 1; }
# SOPS is on only when the instance folder has a .sops.yaml (its creation_rules name the age recipients).
SOPS_ON=""; [[ ! -f "$INSTANCE_DIR/.sops.yaml" ]] || SOPS_ON=1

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
    sops decrypt "$SECRETS" > "$WORK/plain.yaml" || { echo "ERROR: cannot decrypt $SECRETS (no matching age key on this machine?)" >&2; exit 1; }
else
    cp "$SECRETS" "$WORK/plain.yaml"
fi

while read -r path fmt; do
    [[ -n "$path" ]] && printf '%s\t%s\n' "$path" "$(generate "$fmt")"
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

if [[ -n "$encrypted" && ! -s "$WORK/filled" ]]; then
    echo "Nothing to fill; secrets.yaml unchanged."
elif [[ -n "$encrypted" ]]; then
    # One `sops set` per filled key: keeps the file's own recipients and changes only that key; the value goes through stdin.
    while IFS=$'\t' read -r path value; do
        grep -qxF "$path" "$WORK/filled" || continue
        printf '"%s"' "$value" | sops set --value-stdin "$SECRETS" "[\"${path//./\"][\"}\"]"
    done < "$WORK/values.tsv"
    echo "secrets.yaml updated (SOPS-encrypted)."
elif [[ -n "$SOPS_ON" ]]; then
    (cd "$INSTANCE_DIR" && sops encrypt --filename-override secrets.yaml --input-type yaml --output-type yaml "$WORK/new.yaml") > "$WORK/enc.yaml" ||
        { echo "ERROR: sops could not encrypt secrets.yaml; does a creation_rules path_regex in $INSTANCE_DIR/.sops.yaml match secrets.yaml?" >&2; exit 1; }
    sops decrypt --input-type yaml --output-type yaml "$WORK/enc.yaml" >/dev/null ||
        { echo "ERROR: the encrypted secrets.yaml can't be decrypted with a key on this machine; left $SECRETS unchanged" >&2; exit 1; }
    mv "$WORK/enc.yaml" "$SECRETS"
    echo "secrets.yaml written SOPS-encrypted (recipients from $INSTANCE_DIR/.sops.yaml)."
elif [[ -s "$WORK/filled" || ! -f "$SECRETS" ]]; then
    mv "$WORK/new.yaml" "$SECRETS"
    echo "WARNING: secrets.yaml written UNENCRYPTED (no .sops.yaml in $INSTANCE_DIR)."
else
    echo "Nothing to fill; secrets.yaml unchanged."
fi

if [[ -n "$missing" ]]; then
    echo "ERROR: keys missing in secrets.yaml (copy them from deploy/template/secrets.yaml, then re-run):" >&2
    sed 's/^/  /' <<<"$missing" >&2
    exit 1
fi
