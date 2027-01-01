#!/bin/bash
# Deploys the services (helm) for one instance. Needs INSTANCE_DIR (the instance folder): export INSTANCE_DIR=deploy/<instance>; deploy/deploy_services.sh <function>...
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -n "${INSTANCE_DIR:-}" ]] || { echo "ERROR: INSTANCE_DIR is not set; export INSTANCE_DIR=deploy/<instance>" >&2; exit 1; }
[[ -d "$INSTANCE_DIR" ]] || { echo "ERROR: INSTANCE_DIR=$INSTANCE_DIR is not a folder" >&2; exit 1; }
INSTANCE_DIR="$(cd "$INSTANCE_DIR" && pwd)"  # the instance's settings folder
[[ -f "$INSTANCE_DIR/global-values.yaml" ]] || { echo "ERROR: no global-values.yaml in $INSTANCE_DIR; INSTANCE_DIR must be an instance folder" >&2; exit 1; }
[[ "$INSTANCE_DIR" != "$REPO_ROOT/deploy/template" ]] || { echo "ERROR: deploy/template is the starting copy, not an instance; copy it to deploy/<instance>" >&2; exit 1; }

# All secrets for this instance (deploy/generate_secrets.sh).
SECRETS_FILE="${SECRETS_FILE:-$INSTANCE_DIR/secrets.yaml}"
GLOBAL_SECRETS="$SECRETS_FILE"
# Generated cloud infra file — S3 bucket/region + IRSA ARN; non-secret but
# generated (depends on provisioned resources).
CLOUD_VALUES="${CLOUD_VALUES:-$INSTANCE_DIR/cloud-values.yaml}"
# Non-sensitive config passed directly to Helm via -f (keys match chart schemas).
GLOBAL_VALUES="${GLOBAL_VALUES:-$INSTANCE_DIR/global-values.yaml}"
# Optional, per instance, gitignored: Pinnacle event-template rows; layered on the notification-service release when present.
PINNACLE_TEMPLATES="${PINNACLE_TEMPLATES:-$INSTANCE_DIR/pinnacle-templates.yaml}"
# App configs (schemas, consent, email/SMS copy, college lists, aggregator config): the saved copy; settings are app_configs in global-values.yaml.
APP_CONFIGS_DIR="$INSTANCE_DIR/app-configs"

# Reads the anchor itself: global-values.yaml is the only place the switch lives.
function _exchange_enabled() {
    grep -Eq '^_exchange_enabled:[[:space:]]*&exchange_enabled[[:space:]]+true([[:space:]]|$)' "$GLOBAL_VALUES"
}

# Per-release settings: OV_<RELEASE> = <env>/<release>-overrides.yaml, passed right after global-values.yaml; required when deploy/template has one
# (the exchange layer's three only while _exchange_enabled is true).
for _rel in monitoring common-services keycloak notification-service signals search aggregator campaign-manager s3-export sunbird-rc external-secrets openbao exchange; do
    _var="OV_$(tr 'a-z-' 'A-Z_' <<<"$_rel")"; printf -v "$_var" '%s' ""
    if [[ -f "$INSTANCE_DIR/$_rel-overrides.yaml" ]]; then printf -v "$_var" '%s' "$INSTANCE_DIR/$_rel-overrides.yaml"
    elif [[ "$_rel" =~ ^(external-secrets|openbao|exchange)$ ]] && ! _exchange_enabled; then :
    elif [[ -f "$REPO_ROOT/deploy/template/$_rel-overrides.yaml" ]]; then
        echo "ERROR: no $_rel-overrides.yaml in $INSTANCE_DIR; copy it from deploy/template" >&2; exit 1
    fi
done


# Extra helm args appended after every -f overlay on the app charts (not monitoring), e.g. one image tag for one run:
#   EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" deploy/deploy_services.sh deploy_signals   (keys are subchart aliases)
EXTRA_HELM_ARGS="${EXTRA_HELM_ARGS:-}"


# Namespaces.
CS_NS="${CS_NS:-common-services}"
SIGNALS_NS="${SIGNALS_NS:-signals}"
NOTIF_NS="${NOTIF_NS:-bd-notifications}"
SEARCH_NS="${SEARCH_NS:-bd-discover}"
AGG_NS="${AGG_NS:-aggregator}"
MON_NS="${MON_NS:-monitoring}"
CM_NS="${CM_NS:-campaign-manager}"
S3E_NS="${S3E_NS:-s3-export}"
SB_NS="${SB_NS:-sunbird-rc}"
# Exchange layer (on only when _exchange_enabled is true in global-values.yaml). Not overridable:
# OpenBao's TLS certificate, its NetworkPolicy and the SecretStore name these namespaces.
ESO_NS="external-secrets"
BAO_NS="openbao"
EX_NS="exchange"
# Keycloak is a shared common service: its own RELEASE, but it lives in the
# common-services NAMESPACE (deliberate exception to the dir==ns convention).
KC_NS="${KC_NS:-$CS_NS}"

# Helm release names.
CS_REL="${CS_REL:-common-services}"
SIGNALS_REL="${SIGNALS_REL:-signals}"
NOTIF_REL="${NOTIF_REL:-notification-service}"  # also the Service name keycloak and the signals api call
SEARCH_REL="${SEARCH_REL:-search}"  # also the Service name the signals api calls
AGG_REL="${AGG_REL:-aggregator}"
MON_REL="${MON_REL:-monitoring}"
KC_REL="${KC_REL:-keycloak}"
CM_REL="${CM_REL:-campaign-manager}"
S3E_REL="${S3E_REL:-s3-export}"
SB_REL="${SB_REL:-sunbird-rc}"
# Pinned like their namespaces (the OpenBao Service and the External Secrets service account).
ESO_REL="external-secrets"
BAO_REL="openbao"
EX_REL="${EX_REL:-exchange}"

# Chart directories.
CS_DIR="$REPO_ROOT/helm/common-services"
SIGNALS_DIR="$REPO_ROOT/helm/signals"
NOTIF_DIR="$REPO_ROOT/helm/notification-service"
SEARCH_DIR="$REPO_ROOT/helm/search"
AGG_DIR="$REPO_ROOT/helm/aggregator"
MON_DIR="$REPO_ROOT/helm/monitoring"
KC_DIR="$REPO_ROOT/helm/keycloak"
CM_DIR="$REPO_ROOT/helm/campaign-manager"
S3E_DIR="$REPO_ROOT/helm/s3-export"
SB_DIR="$REPO_ROOT/helm/sunbird-rc"
ESO_DIR="$REPO_ROOT/helm/external-secrets"
BAO_DIR="$REPO_ROOT/helm/openbao"
EX_DIR="$REPO_ROOT/helm/exchange"

# OpenBao bring-up (scripts/openbao/). The pod name is pinned by the openbao chart (fullnameOverride). OPENBAO_ENV names
# its policies and roles; it is the instance folder name. The unseal key and the init output (root token + recovery keys)
# are written OFF the cluster, under $HOME: move both into the password manager -- lose the unseal key and the store
# cannot be opened again.
OPENBAO_SCRIPTS="$REPO_ROOT/scripts/openbao"
OPENBAO_POD="${OPENBAO_POD:-openbao-0}"
OPENBAO_ENV="${OPENBAO_ENV:-$(basename "$INSTANCE_DIR")}"
OPENBAO_UNSEAL_KEY_FILE="${OPENBAO_UNSEAL_KEY_FILE:-$HOME/openbao-${OPENBAO_ENV}-unseal.key}"
OPENBAO_INIT_OUT="${OPENBAO_INIT_OUT:-$HOME/openbao-${OPENBAO_ENV}-init.json}"

# Replicas, HPA, PDB and container resources for this instance.
GLOBAL_RESOURCES="${GLOBAL_RESOURCES:-$INSTANCE_DIR/global-resources.yaml}"
[[ -f "$GLOBAL_RESOURCES" ]] || { echo "ERROR: no global-resources.yaml in $INSTANCE_DIR; copy it from deploy/template" >&2; exit 1; }

# Image overrides (repository, tag, pullPolicy) — lives per-environment so each
# deployment can pin its own image tags independently.
# Edit deploy/<instance>/global-images.yaml to change image tags for this instance.
GLOBAL_IMAGES="${GLOBAL_IMAGES:-$INSTANCE_DIR/global-images.yaml}"

# ═══ helm: namespaces + image-pull secret ═════════════════════════════════════
# Create the app namespaces if missing.
function create_namespaces() {
    echo -e "\nCreating namespaces: $CS_NS $NOTIF_NS $SIGNALS_NS $SEARCH_NS $AGG_NS"
    for ns in "$CS_NS" "$NOTIF_NS" "$SIGNALS_NS" "$SEARCH_NS" "$AGG_NS"; do
        kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
    done
}

# Value of a top-level YAML key read from stdin: quotes stripped, a trailing " #" comment and an &anchor dropped.
function yaml_scalar() {
    awk -v k="$1" -v dq='"' -v sq="'" '
        index($0, k ":") == 1 {
            v = substr($0, length(k) + 2); sub(/^[ \t]+/, "", v); sub(/^&[A-Za-z0-9_-]+[ \t]*/, "", v)
            q = substr(v, 1, 1)
            if (q == dq || q == sq) { v = substr(v, 2); i = index(v, q); if (i) v = substr(v, 1, i - 1) }
            else { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v) }
            print v; exit }'
}

# create_image_pull_secret [<user> <pat> <namespace> <secret-name>]; defaults: secrets.yaml login, every existing app namespace, _image_pull_secret from global-images.yaml.
function create_image_pull_secret() {
    local secrets="" ns strict=$(( $# > 0 )) missing=()
    [[ ! -f "$GLOBAL_SECRETS" ]] || secrets=$(cat "$GLOBAL_SECRETS")
    local user="${1:-$(yaml_scalar ghcr_username <<<"$secrets")}"
    local pat="${2:-$(yaml_scalar ghcr_pat <<<"$secrets")}"
    [[ "$user" != UPDATE_THIS_VALUE ]] || user=""
    [[ "$pat" != UPDATE_THIS_VALUE ]] || pat=""
    local ju="${user//\\/\\\\}" jp="${pat//\\/\\\\}"; ju="${ju//\"/\\\"}"; jp="${jp//\"/\\\"}"  # JSON-escaped for the docker config
    local name="${4:-}"
    [[ -n "$name" || ! -f "$GLOBAL_IMAGES" ]] || name=$(yaml_scalar _image_pull_secret <"$GLOBAL_IMAGES")
    name="${name:-ghcr-pull}"
    local namespaces=("${3:-}")
    if [[ -z "${3:-}" ]]; then
        namespaces=()
        for ns in "$CS_NS" "$NOTIF_NS" "$SIGNALS_NS" "$SEARCH_NS" "$AGG_NS" "$CM_NS" "$S3E_NS"; do
            kubectl get ns "$ns" >/dev/null 2>&1 && namespaces+=("$ns")
        done
    fi
    if [[ -z "$user" || -z "$pat" ]]; then
        for ns in ${namespaces[@]+"${namespaces[@]}"}; do
            kubectl -n "$ns" get secret "$name" >/dev/null 2>&1 || missing+=("$ns")
        done
        if (( ${#missing[@]} == 0 )); then
            echo -e "\nNo GHCR login; keeping the existing image pull secret $name."
            return 0
        fi
        if (( strict )); then
            echo "ERROR: no GHCR login and image pull secret $name is missing in: ${missing[*]}; set ghcr_username / ghcr_pat in secrets.yaml or pass <user> <pat>" >&2
            return 1
        fi
        echo -e "\nNo GHCR login (ghcr_username / ghcr_pat in secrets.yaml); skipping image pull secret $name."
        return 0
    fi
    for ns in ${namespaces[@]+"${namespaces[@]}"}; do
        echo "Creating image pull secret $name in $ns"
        kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
        # The token goes through stdin only (printf is a builtin), never argv; `tr -d '\n'` keeps base64 one line on Linux and macOS.
        kubectl apply -n "$ns" -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $name
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: $(printf '{"auths":{"ghcr.io":{"username":"%s","password":"%s","auth":"%s"}}}' "$ju" "$jp" "$(printf '%s:%s' "$user" "$pat" | base64 | tr -d '\n')" | base64 | tr -d '\n')
EOF
    done
}

# Both, in order. Kept because deploy_all_services and the runbooks call it.
function create_namespaces_and_secrets() {
    create_namespaces
    create_image_pull_secret
}

# ═══ helm: deploy individual services ═════════════════════════════════════════
# Each release layers its chart values, then the instance files with -f (later wins).

# 2a-pre) monitoring (Prometheus + Alertmanager + Loki + Alloy + Grafana)
# Deployed before app charts so metrics and alerts are live from first deploy.
function deploy_monitoring() {
    apply_prometheus_crds

    echo -e "\nDeploying monitoring"
    helm upgrade --install "$MON_REL" "$MON_DIR" \
        -n "$MON_NS" --create-namespace \
        -f "$GLOBAL_VALUES" ${OV_MONITORING:+-f "$OV_MONITORING"} \
        -f "$GLOBAL_SECRETS" \
        --wait --timeout 10m
}

# Helm installs subchart CRDs only on first install, so kube-prometheus-stack's CRDs are applied server-side (too big
# for the client-side annotation) from the vendored .tgz before each deploy; not kept in crds/ because Helm would
# bundle them into the release Secret, past etcd's 1 MiB limit.
function apply_prometheus_crds() {
    echo -e "\nApplying prometheus-operator CRDs (helm skips subchart/upgrade CRDs)"
    local tgz tmp
    tgz=$(ls "$MON_DIR"/charts/kube-prometheus-stack-*.tgz 2>/dev/null | head -1)
    if [ -z "$tgz" ]; then
        echo "ERROR: no kube-prometheus-stack-*.tgz found under $MON_DIR/charts/" >&2
        return 1
    fi
    tmp=$(mktemp -d)
    tar -xzf "$tgz" -C "$tmp" kube-prometheus-stack/charts/crds/crds/
    kubectl apply --server-side -f "$tmp/kube-prometheus-stack/charts/crds/crds/"
    rm -rf "$tmp"
}

# 2a) common-services (Kong + cert-manager + ClusterIssuer + Postgres + Redis)
# Postgres/Redis PVCs use the cluster default StorageClass, set by `deploy/provision_infra.sh <cloud> default_sc`.
function deploy_common_services() {
    apply_kong_crds
    apply_prometheus_crds   # Kong's ServiceMonitor needs them even without monitoring
    echo -e "\nDeploying common-services"
    helm upgrade --install "$CS_REL" "$CS_DIR" \
        -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_COMMON_SERVICES:+-f "$OV_COMMON_SERVICES"} \
        -f "$CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

# Helm never installs subchart CRDs on upgrade, so Kong's CRDs (helm/common-services/crds/) are applied
# server-side before every common-services deploy; without them the ingress controller crash-loops.
function apply_kong_crds() {
    echo -e "\nApplying Kong CRDs (helm skips subchart/upgrade CRDs)"
    kubectl apply --server-side -f "$CS_DIR/crds/"
}

# Scalar at a dotted path (block mappings only), quotes and comment stripped; empty when absent.
function _yaml_get() {
    awk -v want="$2" '
        { sub(/\r$/, "") }
        match($0, /^ *[A-Za-z0-9_-]+:/) {
            end = RLENGTH; ind = match($0, /[^ ]/) - 1; key = substr($0, ind + 1, end - ind - 1)
            while (d > 0 && indent[d] >= ind) d--
            name[++d] = key; indent[d] = ind
            p = name[1]; for (i = 2; i <= d; i++) p = p "." name[i]
            if (p == want) {
                v = substr($0, end + 1); sub(/^[ \t]+/, "", v); sub(/^#.*/, "", v); sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
                gsub(/^["\047]|["\047]$/, "", v); print v; exit
            }
        }' "$1"
}

# One key from the app_configs: block of global-values.yaml, quotes and trailing comment stripped; fails when missing.
function app_config() {
    local v
    v=$(_yaml_get "$GLOBAL_VALUES" "app_configs.$1")
    [[ -n "$v" ]] || { echo "ERROR: app_configs.$1 is missing or empty in $GLOBAL_VALUES" >&2; return 1; }
    echo "$v"
}

# _network / _brand / _college_dataset from global-values.yaml, the inputs the app configs are fetched for.
function _app_config_inputs() {
    local k
    for k in _network _brand _college_dataset; do
        printf '%s=%s\n' "${k#_}" "$(grep -E "^$k:" "$GLOBAL_VALUES" | head -n1 | sed -E "s/\r$//; s/^$k:[[:space:]]*(&[A-Za-z0-9_-]+[[:space:]]*)?//; s/[[:space:]]+#.*$//; s/^[\"']//; s/[\"']$//")"
    done
}

# Full commit SHA of repo $1 at ref $2 (branch, tag or SHA); uses SCHEMAS_PAT when set, so private repos resolve too.
function _resolve_ref() {
    local sha auth=()
    [[ -n "${SCHEMAS_PAT:-}" ]] && auth=(-H "Authorization: Bearer $SCHEMAS_PAT")
    sha=$(curl -fsSL --max-time 30 --retry 2 ${auth[@]+"${auth[@]}"} -H "Accept: application/vnd.github.sha" \
        "https://api.github.com/repos/$1/commits/$2" 2>/dev/null) || sha=""
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: cannot resolve $1@$2 to a commit (a private repo needs SCHEMAS_PAT with Contents: read)" >&2; return 1; }
    echo "$sha"
}

# Download the refs in app_configs (global-values.yaml) into app-configs/ (replaced only when every file arrived) and write app-configs/SOURCE.
function fetch_app_configs() {
    local tmp s_repo s_ref s_sha cfg_repo cfg_ref cfg_sha cfg_dir cfg_file con_repo con_ref con_sha con_dir
    s_repo=$(app_config schemas_repo) && s_ref=$(app_config schemas_ref) \
        && cfg_repo=$(app_config aggregator_config_repo) && cfg_ref=$(app_config aggregator_config_ref) \
        && cfg_dir=$(app_config aggregator_config_dir) && cfg_file=$(app_config aggregator_config_file) \
        && con_repo=$(app_config aggregator_consent_repo) && con_ref=$(app_config aggregator_consent_ref) \
        && con_dir=$(app_config aggregator_consent_dir) || return 1
    # Resolve first and fetch at the commit, so SOURCE records exactly what was saved.
    s_sha=$(_resolve_ref "$s_repo" "$s_ref") && cfg_sha=$(_resolve_ref "$cfg_repo" "$cfg_ref") \
        && con_sha=$(_resolve_ref "$con_repo" "$con_ref") || return 1
    tmp=$(mktemp -d "$INSTANCE_DIR/.app-configs.XXXXXX")
    if bash "$REPO_ROOT/scripts/fetch-configs.sh" signals --global-values "$GLOBAL_VALUES" --out "$tmp" \
            --repo "$s_repo" --ref "$s_sha" \
        && bash "$REPO_ROOT/scripts/fetch-configs.sh" aggregator --global-values "$GLOBAL_VALUES" --out "$tmp" \
            --repo "$s_repo" --ref "$s_sha" \
            --config-repo "$cfg_repo" --config-ref "$cfg_sha" --config-dir "$cfg_dir" --config-file "$cfg_file" \
            --consent-repo "$con_repo" --consent-ref "$con_sha" --consent-dir "$con_dir"; then
        {
            echo "# Written by deploy_services.sh fetch_app_configs; deploys use the files next to it as they are."
            echo "fetched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            _app_config_inputs
            echo "schemas=$s_repo@$s_ref $s_sha"
            echo "aggregator_config=$cfg_repo@$cfg_ref $cfg_sha"
            echo "aggregator_consent=$con_repo@$con_ref $con_sha"
        } > "$tmp/SOURCE"
        rm -rf "$APP_CONFIGS_DIR" && mv "$tmp" "$APP_CONFIGS_DIR"
        echo "App configs saved in $APP_CONFIGS_DIR"
    else
        rm -rf "$tmp"
        echo "ERROR: fetching app configs failed; $APP_CONFIGS_DIR left unchanged" >&2
        return 1
    fi
}

# Put app-configs/ into the charts (fetching first when source is fetch); once per deploy_services.sh run.
APP_CONFIGS_APPLIED=""
function use_app_configs() {
    [[ -z "$APP_CONFIGS_APPLIED" ]] || return 0
    local source h
    source=$(app_config source) || return 1
    case "$source" in
        fetch) fetch_app_configs || return 1 ;;
        local) ;;
        *) echo "ERROR: app_configs.source in $GLOBAL_VALUES must be local or fetch (got '$source')" >&2; return 1 ;;
    esac
    if [[ ! -f "$APP_CONFIGS_DIR/SOURCE" ]]; then
        echo "ERROR: no saved app configs in $APP_CONFIGS_DIR; run: deploy/deploy_services.sh fetch_app_configs" >&2; return 1
    fi
    if [[ "$(_app_config_inputs)" != "$(grep -E '^(network|brand|college_dataset)=' "$APP_CONFIGS_DIR/SOURCE")" ]]; then
        echo "ERROR: $APP_CONFIGS_DIR was fetched for another network/brand/college dataset than global-values.yaml; run: deploy/deploy_services.sh fetch_app_configs" >&2
        return 1
    fi
    [[ -f "$APP_CONFIGS_DIR/notification-service/charts/notification-service/files/catalogue/ns-catalogue.aggregator.json" ]] \
        || echo "WARNING: $APP_CONFIGS_DIR has no ns-catalogue.aggregator.json, so notification-service will not load aggregator's templates; run: deploy/deploy_services.sh fetch_app_configs" >&2
    h="$REPO_ROOT/helm"
    rm -f "$h"/signals/charts/api/files/networks/*.json "$h"/signals/charts/api/files/consent/*.json "$h"/signals/charts/api/files/config/*.json \
          "$h"/notification-service/charts/notification-service/files/catalogue/ns-catalogue{,.aggregator}.json \
          "$h"/signals/charts/ui/files/reference/*.json "$h"/aggregator/charts/web/files/reference/*.json \
          "$h"/aggregator/files/consent/consent.json "$h"/aggregator/files/network-config/aggregator.config.yaml
    rm -rf "$h"/signals/charts/api/files/messages "$h"/signals/charts/api/files/sms "$h"/signals/charts/api/files/locales
    [[ -f "$h/signals/charts/notification-service/Chart.yaml" ]] || rm -rf "$h/signals/charts/notification-service"  # leftover catalogue dir; helm reads it as a broken subchart
    cp -R "$APP_CONFIGS_DIR/signals" "$APP_CONFIGS_DIR/notification-service" "$APP_CONFIGS_DIR/aggregator" "$h/"
    mkdir -p "$h/search/charts/search/files/networks"  # search indexes the same network schemas
    rm -f "$h"/search/charts/search/files/networks/*.json
    cp "$h"/signals/charts/api/files/networks/*.json "$h/search/charts/search/files/networks/"
    echo "App configs: $(grep '^schemas=' "$APP_CONFIGS_DIR/SOURCE")"
    APP_CONFIGS_APPLIED=1
}

# Shared Keycloak: its own release in the common-services namespace, after common-services and before signals.
# Not a common-services subchart: its database comes from a post-install hook, which would deadlock with --wait.
function deploy_keycloak() {
    echo -e "\nDeploying keycloak (shared realm, both DPGs) into $KC_NS"
    helm upgrade --install "$KC_REL" "$KC_DIR" \
        -n "$KC_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_KEYCLOAK:+-f "$OV_KEYCLOAK"} \
        -f "$CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

function deploy_notification_service() {
    apply_prometheus_crds   # for its ServiceMonitor and PrometheusRule
    echo -e "\nDeploying notification-service"
    use_app_configs
    local args=(-f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_NOTIFICATION_SERVICE:+-f "$OV_NOTIFICATION_SERVICE"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS")
    [[ -f "$PINNACLE_TEMPLATES" ]] && args+=(-f "$PINNACLE_TEMPLATES")
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if helm template "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" "${args[@]}" $EXTRA_HELM_ARGS | grep -q '^ *imagePullSecrets:'; then create_image_pull_secret "" "" "$NOTIF_NS"; fi
    # --atomic: a failed rollout restores the previous catalogue, so no later restart boots on the bad one.
    helm upgrade --install "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --atomic --wait --timeout 10m
}

function deploy_signals() {
    echo -e "\nDeploying signals"
    use_app_configs
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" \
        -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} \
        -f "$CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# After signals: the search worker needs the item_search table the signals migrate job creates.
function deploy_search() {
    echo -e "\nDeploying search"
    use_app_configs
    local args=(-f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SEARCH:+-f "$OV_SEARCH"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS")
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if helm template "$SEARCH_REL" "$SEARCH_DIR" -n "$SEARCH_NS" "${args[@]}" $EXTRA_HELM_ARGS | grep -q '^ *imagePullSecrets:'; then create_image_pull_secret "" "" "$SEARCH_NS"; fi
    helm upgrade --install "$SEARCH_REL" "$SEARCH_DIR" -n "$SEARCH_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# 2c) aggregator (web, api, worker, keycloak) — uses shared common-services DBs
function deploy_aggregator() {
    echo -e "\nDeploying aggregator"
    use_app_configs
    local src schemas_repo schemas_ref  # the aggregator pods fetch network.json from the commit saved in app-configs/SOURCE
    src=$(grep -E '^schemas=' "$APP_CONFIGS_DIR/SOURCE" | head -n1); src=${src#schemas=}
    schemas_repo=${src%%@*}; schemas_ref=${src##* }
    [[ "$schemas_ref" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: no schemas commit in $APP_CONFIGS_DIR/SOURCE; run: deploy/deploy_services.sh fetch_app_configs" >&2; return 1; }
    helm upgrade --install "$AGG_REL" "$AGG_DIR" \
        -n "$AGG_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_AGGREGATOR:+-f "$OV_AGGREGATOR"} \
        -f "$CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        --set "global.networkSource.repo=$schemas_repo" \
        --set "global.networkSource.ref=$schemas_ref" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
    # subPath mounts don't hot-update and the config is boot-cached in-process, so a
    # config-only change leaves the Deployment spec untouched and helm rolls nothing.
    restart_aggregator_config_consumers
}

# Restarts the workloads that subPath-mount the network-config / consent ConfigMaps so config changes apply.
# Never fails (warns and returns 0), so deploy_all_services still reaches fix_acme_issuer_uri.
function restart_aggregator_config_consumers() {
    local dep failed=""
    echo "Restarting aggregator config consumers (subPath mounts don't hot-update)"
    for dep in "$AGG_REL-api" "$AGG_REL-worker" "$AGG_REL-web"; do
        if ! kubectl -n "$AGG_NS" get deploy "$dep" >/dev/null 2>&1; then
            echo "  (skip: deploy/$dep not found in $AGG_NS)"
            continue
        fi
        if ! kubectl -n "$AGG_NS" rollout restart "deploy/$dep"; then
            echo "  ⚠ could not restart deploy/$dep" >&2
            failed="$failed $dep"
            continue
        fi
        if ! kubectl -n "$AGG_NS" rollout status "deploy/$dep" --timeout=5m; then
            echo "  ⚠ deploy/$dep not Ready within 5m" >&2
            failed="$failed $dep"
        fi
    done
    if [ -n "$failed" ]; then
        echo "  ⚠ config restart incomplete for:${failed}" >&2
        echo "    The helm release is applied, but these pods may still be serving the" >&2
        echo "    PREVIOUS aggregator.config.yaml / consent. Investigate with:" >&2
        echo "      kubectl -n $AGG_NS get pods" >&2
        echo "      kubectl -n $AGG_NS logs deploy/<name> --tail=100" >&2
        echo "    then re-run: deploy/deploy_services.sh restart_aggregator_config_consumers" >&2
    fi
    return 0
}

# Renders nothing unless global.enabled / its sync toggles are on in campaign-manager-overrides.yaml.
function deploy_campaign_manager() {
    echo -e "\nDeploying campaign-manager"
    local args=(-f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_CAMPAIGN_MANAGER:+-f "$OV_CAMPAIGN_MANAGER"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS") rendered
    rendered=$(helm template "$CM_REL" "$CM_DIR" -n "$CM_NS" "${args[@]}" $EXTRA_HELM_ARGS)
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if grep -q '^ *imagePullSecrets:' <<<"$rendered"; then create_image_pull_secret "" "" "$CM_NS"; fi
    helm upgrade --install "$CM_REL" "$CM_DIR" -n "$CM_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

function deploy_s3_exporter() {
    echo -e "\nDeploying s3-export"
    local args=(-f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_S3_EXPORT:+-f "$OV_S3_EXPORT"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS") rendered
    rendered=$(helm template "$S3E_REL" "$S3E_DIR" -n "$S3E_NS" "${args[@]}" $EXTRA_HELM_ARGS)
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if grep -q '^ *imagePullSecrets:' <<<"$rendered"; then create_image_pull_secret "" "" "$S3E_NS"; fi
    helm upgrade --install "$S3E_REL" "$S3E_DIR" -n "$S3E_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

function deploy_sunbird_rc() {
    echo -e "\nDeploying sunbird-rc"
    # No --wait: identity is Ready only after Vault's post-install setup hook has run.
    helm upgrade --install "$SB_REL" "$SB_DIR" -n "$SB_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SUNBIRD_RC:+-f "$OV_SUNBIRD_RC"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" \
        $EXTRA_HELM_ARGS \
        --timeout 10m
    if kubectl -n "$SB_NS" get deploy "$SB_REL-identity-service" >/dev/null 2>&1; then
        kubectl -n "$SB_NS" rollout status statefulset/vault --timeout=10m
        kubectl -n "$SB_NS" rollout status "deploy/$SB_REL-identity-service" --timeout=10m
    fi
}

# ═══ helm: exchange layer ═════════════════════════════════════════════════════
# external-secrets → openbao → (CA + AppRole credentials) → exchange, after search (the adapter syncs into it).
# Deployed only when _exchange_enabled is true in global-values.yaml; the same switch makes common-services'
# bootstrap Job create the registry's Postgres role + database, so deploy_common_services must have run with it on first.


# External Secrets Operator + its CRDs. Before openbao: that release creates a
# SecretStore, a kind whose CRD this one installs. Scoped to $EX_NS, which must exist first.
function deploy_external_secrets() {
    echo -e "\nDeploying external-secrets"
    kubectl get ns "$EX_NS" >/dev/null 2>&1 || kubectl create ns "$EX_NS"
    helm upgrade --install "$ESO_REL" "$ESO_DIR" \
        -n "$ESO_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_EXTERNAL_SECRETS:+-f "$OV_EXTERNAL_SECRETS"} \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

# `bao status` needs no token and prints JSON even while sealed or uninitialised
# (it exits non-zero then), so the JSON is read, not the exit code.
function _bao_status() {
    kubectl -n "$BAO_NS" exec "$OPENBAO_POD" -c openbao -- bao status -format=json 2>/dev/null || true
}

# The unseal key Secret, created here and never by the chart: it must not be in
# git, and it must outlive the cluster. Reuses the key file when one exists, and
# refuses to invent a new key over a store that already holds data -- a new key
# would not open it, and the pod would just come up sealed.
function create_openbao_unseal_key() {
    kubectl get ns "$BAO_NS" >/dev/null 2>&1 || kubectl create ns "$BAO_NS"
    if kubectl -n "$BAO_NS" get secret openbao-unseal-key >/dev/null 2>&1; then
        echo "✔ unseal key Secret exists"
        return 0
    fi
    if [[ -f "$OPENBAO_UNSEAL_KEY_FILE" ]]; then
        echo "reusing the unseal key in $OPENBAO_UNSEAL_KEY_FILE"
    elif kubectl -n "$BAO_NS" get pvc "data-$OPENBAO_POD" >/dev/null 2>&1; then
        echo "ERROR: OpenBao already has data (PVC data-$OPENBAO_POD) but Secret openbao-unseal-key" >&2
        echo "       is gone and $OPENBAO_UNSEAL_KEY_FILE does not exist. A new key would not open" >&2
        echo "       that store. Restore the original key file from the password manager and re-run." >&2
        exit 1
    elif [[ "${GITHUB_ACTIONS:-}" == true ]]; then
        echo "ERROR: no OpenBao unseal key yet. The first bring-up must run by hand from a machine" >&2
        echo "       with cluster access (bash deploy_services.sh deploy_openbao): a key generated on a" >&2
        echo "       CI runner is lost when the job ends." >&2
        exit 1
    else
        echo "generating the unseal key -> $OPENBAO_UNSEAL_KEY_FILE"
        (umask 077; openssl rand -out "$OPENBAO_UNSEAL_KEY_FILE" 32)
    fi
    kubectl -n "$BAO_NS" create secret generic openbao-unseal-key \
        --from-file=unseal.key="$OPENBAO_UNSEAL_KEY_FILE"
    echo "⚠ move $OPENBAO_UNSEAL_KEY_FILE into the password manager. It is the only way to"
    echo "  open this OpenBao if the Secret is ever lost."
}

# Initialise + configure (scripts/openbao/openbao-configure.sh) unless it already
# is: initialised, unsealed and with the openbao-operator ServiceAccount that
# configure creates. That check needs no token. Not configured yet needs the root
# token, from BAO_TOKEN or $OPENBAO_INIT_OUT. A later change to openbao-configure.sh
# reaches an existing store only by re-running it by hand with the root token
# (BAO_TOKEN=<root token> scripts/openbao/openbao-configure.sh --env <instance> ...).
function configure_openbao() {
    local initialized="" sealed="" status="" i exchange_id
    exchange_id="$(_exchange_id)"
    [[ "$exchange_id" != "exchange.domain.com" ]] || exchange_id=""
    for i in $(seq 1 30); do
        status="$(_bao_status)"
        initialized="$(jq -r .initialized <<<"$status" 2>/dev/null || true)"
        sealed="$(jq -r .sealed <<<"$status" 2>/dev/null || true)"
        [[ "$initialized" == true || "$initialized" == false ]] && break
        sleep 2
    done
    if [[ "$initialized" != true && "$initialized" != false ]]; then
        echo "ERROR: could not reach OpenBao in $BAO_NS/$OPENBAO_POD" >&2
        exit 1
    fi
    if [[ "$initialized" == true && "$sealed" == false ]] &&
       kubectl -n "$BAO_NS" get serviceaccount openbao-operator >/dev/null 2>&1; then
        echo "✔ OpenBao is initialised, unsealed and configured"
        # A store configured before the SecretStore moved to $EX_NS still binds the
        # external-secrets role to the old namespace, and has no exchange policies.
        if [[ "$(kubectl -n "$EX_NS" get secretstore openbao -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == False ]]; then
            echo "⚠ SecretStore $EX_NS/openbao is not Ready. A store configured before it moved to $EX_NS needs" >&2
            echo "  openbao-configure.sh once more with the root token:" >&2
            echo "    BAO_TOKEN=<root token> $OPENBAO_SCRIPTS/openbao-configure.sh --env $OPENBAO_ENV --eso-namespace $EX_NS --exchange-id $(_exchange_id)" >&2
        fi
        return 0
    fi
    if [[ "$initialized" == true && "$sealed" != false ]]; then
        echo "ERROR: OpenBao in $BAO_NS/$OPENBAO_POD is sealed (bao status: $status)." >&2
        echo "       It unseals itself from the openbao-unseal-key Secret; check that Secret and the pod log." >&2
        exit 1
    fi
    if [[ "$initialized" == false && "${GITHUB_ACTIONS:-}" == true ]]; then
        echo "ERROR: OpenBao is not initialised. Initialise it by hand from a machine with cluster" >&2
        echo "       access (bash deploy_services.sh deploy_openbao): on a CI runner the root token and" >&2
        echo "       recovery keys would be lost when the job ends." >&2
        exit 1
    fi
    if [[ "$initialized" == true && -z "${BAO_TOKEN:-}" && ! -f "$OPENBAO_INIT_OUT" ]]; then
        echo "ERROR: OpenBao is initialised but not configured (no openbao-operator ServiceAccount in" >&2
        echo "       $BAO_NS), and there is no root token to configure it with (no BAO_TOKEN, no" >&2
        echo "       $OPENBAO_INIT_OUT). With it:" >&2
        echo "         BAO_TOKEN=... bash deploy_services.sh configure_openbao" >&2
        exit 1
    fi
    echo -e "\nConfiguring OpenBao (scripts/openbao/openbao-configure.sh)"
    "$OPENBAO_SCRIPTS/openbao-configure.sh" --env "$OPENBAO_ENV" \
        --namespace "$BAO_NS" --pod "$OPENBAO_POD" \
        --eso-namespace "$EX_NS" --init-out "$OPENBAO_INIT_OUT" \
        ${exchange_id:+--exchange-id "$exchange_id"}
    if [[ "$initialized" == false ]]; then
        echo "⚠ the root token and recovery keys are in $OPENBAO_INIT_OUT -- move that file"
        echo "  into the password manager and delete it."
    fi
}

# OpenBao, its TLS certificate and the SecretStore. NO --wait: the pod is
# not Ready until the store is initialised, which configure_openbao does once the
# pod is Running. The StatefulSet uses OnDelete, so a values change reaches the
# pod only when it is deleted by hand.
function deploy_openbao() {
    local cmd phase="" i
    for cmd in jq openssl; do
        command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not installed (needed for the OpenBao bring-up)" >&2; exit 1; }
    done
    create_openbao_unseal_key
    echo -e "\nDeploying openbao"
    helm upgrade --install "$BAO_REL" "$BAO_DIR" \
        -n "$BAO_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_OPENBAO:+-f "$OV_OPENBAO"} \
        $EXTRA_HELM_ARGS \
        --timeout 5m
    echo "waiting for $BAO_NS/$OPENBAO_POD to be Running"
    for i in $(seq 1 120); do
        phase="$(kubectl -n "$BAO_NS" get pod "$OPENBAO_POD" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "$phase" == Running ]] && break
        sleep 5
    done
    if [[ "$phase" != Running ]]; then
        echo "ERROR: $BAO_NS/$OPENBAO_POD is not Running after 10 minutes (phase: ${phase:-absent})." >&2
        echo "       kubectl -n $BAO_NS describe pod $OPENBAO_POD" >&2
        exit 1
    fi
    configure_openbao
    kubectl -n "$BAO_NS" wait --for=condition=Ready "pod/$OPENBAO_POD" --timeout=5m
}

# The exchange id: the _exchange_id anchor in global-values.yaml, read the same
# way as the switch above.
function _exchange_id() {
    sed -nE 's/^_exchange_id:[[:space:]]*&exchange_id[[:space:]]+"([^"]*)".*/\1/p' "$GLOBAL_VALUES" | head -n 1
}

# What the exchange release needs from OpenBao, in its namespace: the CA that
# signs OpenBao's certificate (ConfigMap openbao-ca, refreshed every run), and
# the AppRole credentials the adapter, keygen and the toolbox log in with (Secrets
# exchange-adapter-vault, exchange-keygen-vault and exchange-toolbox-vault). Creating the credentials
# takes a token once: BAO_TOKEN, else a short-lived exchange-admin login (openbao-login.sh),
# else the root token in $OPENBAO_INIT_OUT for a store configured before that role existed;
# after that a re-run finds them and needs none. Rotate with
# scripts/openbao/openbao-exchange-approles.sh --rotate.
function configure_exchange_vault() {
    local id ca root="" s ok=true
    id="$(_exchange_id)"
    if [[ -z "$id" || "$id" == "exchange.domain.com" ]]; then
        echo "ERROR: set _exchange_id in $GLOBAL_VALUES to this exchange's public host. It names the" >&2
        echo "       signing keys and the registry record, so it cannot change casually later." >&2
        exit 1
    fi
    kubectl get ns "$EX_NS" >/dev/null 2>&1 || kubectl create ns "$EX_NS"
    ca="$(kubectl -n "$BAO_NS" get secret openbao-server-tls -o jsonpath='{.data.ca\.crt}' | base64 --decode)"
    if [[ -z "$ca" ]]; then
        echo "ERROR: no ca.crt in $BAO_NS/openbao-server-tls -- is cert-manager issuing OpenBao's certificate?" >&2
        exit 1
    fi
    kubectl -n "$EX_NS" create configmap openbao-ca --from-literal=ca.crt="$ca" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "✔ OpenBao CA copied to $EX_NS/openbao-ca"
    for s in exchange-adapter-vault exchange-keygen-vault exchange-toolbox-vault; do
        [[ "$(kubectl -n "$EX_NS" get secret "$s" -o jsonpath='{.metadata.annotations.bluedots/exchange-id}' 2>/dev/null || true)" == "$id" ]] || ok=false
    done
    if [[ "$ok" == true ]]; then
        echo "✔ AppRole credentials for $id present"
        return 0
    fi
    if [[ -n "${BAO_TOKEN:-}" ]]; then
        root="$BAO_TOKEN"
    elif root="$("$OPENBAO_SCRIPTS/openbao-login.sh" --env "$OPENBAO_ENV" --role exchange-admin \
                  --namespace "$BAO_NS" --pod "$OPENBAO_POD")" && [[ -n "$root" ]]; then
        echo "✔ logged in to OpenBao as exchange-admin"
    elif [[ -f "$OPENBAO_INIT_OUT" ]]; then
        root="$(jq -r '.root_token // empty' "$OPENBAO_INIT_OUT")"
    fi
    if [[ -z "$root" ]]; then
        echo "ERROR: the exchange's AppRole credentials for $id do not exist yet, and creating them" >&2
        echo "       takes an exchange-admin login (openbao-configure.sh --exchange-id creates that role; the" >&2
        echo "       login above failed) or OpenBao's root token, which is not here (no BAO_TOKEN, no $OPENBAO_INIT_OUT)." >&2
        if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
            echo "       Run it once by hand from a machine with cluster access:" >&2
        fi
        echo "         BAO_TOKEN=<root token> bash deploy_services.sh configure_exchange_vault" >&2
        exit 1
    fi
    BAO_TOKEN="$root" "$OPENBAO_SCRIPTS/openbao-exchange-approles.sh" --exchange-id "$id" \
        --namespace "$BAO_NS" --pod "$OPENBAO_POD" --exchange-namespace "$EX_NS"
}

# Registry, adapter, keygen hook Job and front door. The registry's database and
# role come from common-services' bootstrap Job.
function deploy_exchange() {
    echo -e "\nDeploying exchange"
    local args=(-f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_EXCHANGE:+-f "$OV_EXCHANGE"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS")
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if helm template "$EX_REL" "$EX_DIR" -n "$EX_NS" "${args[@]}" $EXTRA_HELM_ARGS | grep -q '^ *imagePullSecrets:'; then create_image_pull_secret "" "" "$EX_NS"; fi
    helm upgrade --install "$EX_REL" "$EX_DIR" -n "$EX_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# The whole layer, in order. Safe to re-run: every step checks before it acts.
function deploy_exchange_layer() {
    if ! _exchange_enabled; then
        echo "ERROR: _exchange_enabled is not true in $GLOBAL_VALUES. Set it, run generate_secrets.sh for the" >&2
        echo "       registry password and adapter key, then deploy_common_services, deploy_signals and deploy_search first." >&2
        exit 1
    fi
    deploy_external_secrets
    deploy_openbao
    configure_exchange_vault
    deploy_exchange
}

# ═══ helm: deploy everything ══════════════════════════════════════════════════
# 3) Full stack, in dependency order: namespaces+secrets → common-services →
#    keycloak → notification-service → signals → search → [exchange layer] → aggregator → campaign-manager → sunbird-rc.
function deploy_all_services() {
    preflight
    create_namespaces_and_secrets
    deploy_monitoring
    deploy_common_services
    deploy_keycloak
    deploy_notification_service
    deploy_signals
    deploy_search
    if _exchange_enabled; then
        deploy_exchange_layer
    fi
    deploy_aggregator
    deploy_campaign_manager
    deploy_sunbird_rc
    fix_acme_issuer_uri
    echo -e "\n✔ all releases deployed: monitoring, common-services, keycloak, notification-service, signals, search,$(_exchange_enabled && echo ' external-secrets, openbao, exchange,') aggregator, campaign-manager, sunbird-rc"
}

# Works around cert-manager#7846 (v1.20.2 never stores the ClusterIssuer's ACME account URI, so orders fail):
# recovers the URI from a challenge URL, patches the issuer status and clears the stuck certificate chains.
function fix_acme_issuer_uri() {
    local uri server acct chall
    uri=$(kubectl get clusterissuer letsencrypt-prod -o jsonpath='{.status.acme.uri}' 2>/dev/null || true)
    if [ -n "$uri" ]; then
        echo -e "\n✔ ClusterIssuer status.acme.uri already set: $uri"
        return 0
    fi
    echo -e "\nClusterIssuer status.acme.uri blank (cert-manager#7846) — recovering from challenge URL"
    # A challenge only exists once a Certificate kicks off; certs are created by
    # ingress-shim right after the signals/aggregator ingresses land. Poll.
    for _ in $(seq 1 24); do
        chall=$(kubectl get challenge -A -o jsonpath='{.items[0].spec.url}' 2>/dev/null || true)
        [ -n "$chall" ] && break
        sleep 5
    done
    if [ -z "$chall" ]; then
        echo "WARN: no ACME challenge found to recover the account id from." >&2
        echo "      If certificates stay un-ready, patch manually:" >&2
        echo "      kubectl patch clusterissuer letsencrypt-prod --subresource=status --type=merge -p '{\"status\":{\"acme\":{\"uri\":\"<server>/acme/acct/<id>\"}}}'" >&2
        return 0
    fi
    acct=$(echo "$chall" | sed -E 's#.*/acme/chall/([0-9]+)/.*#\1#')
    server=$(kubectl get clusterissuer letsencrypt-prod -o jsonpath='{.spec.acme.server}' | sed 's#/directory$##')
    kubectl patch clusterissuer letsencrypt-prod --subresource=status --type=merge \
        -p "{\"status\":{\"acme\":{\"uri\":\"${server}/acme/acct/${acct}\"}}}"
    echo "✔ patched issuer uri → ${server}/acme/acct/${acct}"
    # Orders/challenges created during the loop are signed with a bad kid and
    # can't recover; delete the whole chain (incl. certs + secrets) so
    # ingress-shim recreates everything against the now-stable account.
    for ns in "$SIGNALS_NS" "$SEARCH_NS" "$AGG_NS"; do
        kubectl delete order,certificaterequest,challenge,certificate -n "$ns" --all --ignore-not-found 2>/dev/null || true
        kubectl delete secret -n "$ns" --field-selector type=kubernetes.io/tls --ignore-not-found 2>/dev/null || true
    done
    echo "✔ cleared poisoned cert chains; certificates will reissue (watch: kubectl get certificate -A)"
}

# ═══ helm: destroy individual services ════════════════════════════════════════
# 4) Uninstall each release and delete its namespace. Reverse of deploy order.

function destroy_monitoring() {
    echo -e "\nDestroying monitoring"
    helm uninstall "$MON_REL" -n "$MON_NS" || true
    kubectl delete namespace "$MON_NS" --wait=true --timeout=120s || true
}

function destroy_aggregator() {
    echo -e "\nDestroying aggregator"
    helm uninstall "$AGG_REL" -n "$AGG_NS" || true
    kubectl delete namespace "$AGG_NS" --wait=true --timeout=120s || true
}

# Removes only the keycloak release; it shares the common-services namespace, which must stay.
# The keycloak database survives; deleting the common-services namespace would wipe identity for both DPGs.
function destroy_keycloak() {
    echo -e "\nDestroying keycloak (release only — namespace $KC_NS is left intact)"
    helm uninstall "$KC_REL" -n "$KC_NS" || true
}

function destroy_common_services() {
    echo -e "\nDestroying common-services"
    helm uninstall "$CS_REL" -n "$CS_NS" || true
    kubectl delete namespace "$CS_NS" --wait=true --timeout=120s || true
    cleanup_cert_manager_leftovers
}

# Removes what helm uninstall leaves of cert-manager: kept CRDs, their CRs and the hook ClusterIssuer
# whose stale ACME status breaks the next install.
function cleanup_cert_manager_leftovers() {
    echo -e "\nCleaning up cert-manager leftovers (CRDs, webhooks, ACME account key)"
    kubectl delete crd \
        challenges.acme.cert-manager.io \
        orders.acme.cert-manager.io \
        certificaterequests.cert-manager.io \
        certificates.cert-manager.io \
        clusterissuers.cert-manager.io \
        issuers.cert-manager.io \
        --ignore-not-found
    kubectl delete validatingwebhookconfiguration,mutatingwebhookconfiguration \
        -l app.kubernetes.io/instance="$CS_REL" --ignore-not-found
    # Stale ACME account key = broken issuer on next install. Namespace deletion
    # above usually removes it, but be explicit in case the namespace survived.
    kubectl delete secret letsencrypt-prod-account-key -n "$CS_NS" --ignore-not-found 2>/dev/null || true
}

function destroy_search() {
    echo -e "\nDestroying search"
    helm uninstall "$SEARCH_REL" -n "$SEARCH_NS" || true
    kubectl delete namespace "$SEARCH_NS" --wait=true --timeout=120s || true
}

function destroy_notification_service() {
    echo -e "\nDestroying notification-service"
    helm uninstall "$NOTIF_REL" -n "$NOTIF_NS" || true
    kubectl delete namespace "$NOTIF_NS" --wait=true --timeout=120s || true
}

# Never deletes the namespace: that deletes vault-keys, and Vault's data can then never be unsealed.
function destroy_sunbird_rc() {
    echo -e "\nDestroying sunbird-rc (release only — namespace $SB_NS, its Secrets and PVCs are left intact)"
    helm uninstall "$SB_REL" -n "$SB_NS" || true
}

function destroy_exchange() {
    echo -e "\nDestroying exchange"
    helm uninstall "$EX_REL" -n "$EX_NS" || true
    kubectl delete namespace "$EX_NS" --wait=true --timeout=120s || true
}

# Release only. The namespace is KEPT on purpose: it holds the data PVC (every
# key in the store) and the unseal-key Secret, and helm leaves StatefulSet PVCs
# behind anyway. Wiping the store for good is irreversible and deliberately a
# separate, manual step:
#   kubectl delete namespace openbao
function destroy_openbao() {
    echo -e "\nDestroying openbao (release only -- namespace $BAO_NS, its PVC and unseal key are kept)"
    helm uninstall "$BAO_REL" -n "$BAO_NS" || true
}

# Its CRDs are part of the release, so this also deletes every ExternalSecret and
# SecretStore in the cluster. The Secrets they created stay.
function destroy_external_secrets() {
    echo -e "\nDestroying external-secrets"
    helm uninstall "$ESO_REL" -n "$ESO_NS" || true
    kubectl delete namespace "$ESO_NS" --wait=true --timeout=120s || true
}

function destroy_signals() {
    echo -e "\nDestroying signals"
    helm uninstall "$SIGNALS_REL" -n "$SIGNALS_NS" || true
    kubectl delete namespace "$SIGNALS_NS" --wait=true --timeout=120s || true
}

# ═══ helm: cleanup everything ═════════════════════════════════════════════════
# 5) Tear down everything in reverse dependency order.
function cleanup_all_services() {
    destroy_sunbird_rc
    destroy_aggregator
    destroy_exchange
    destroy_openbao
    destroy_external_secrets
    destroy_search
    destroy_signals
    destroy_notification_service
    destroy_keycloak
    destroy_common_services
    destroy_monitoring
    echo -e "\n✔ all releases removed"
}

# ═══ helm: static checks / dev helpers ════════════════════════════════════════

# Verify tooling + cluster reachable + the 3 generated values files exist.
# yq is no longer needed (no slicing) — only helm + kubectl.
function preflight() {
    command -v helm    >/dev/null || { echo "ERROR: helm not installed"    >&2; exit 1; }
    command -v kubectl >/dev/null || { echo "ERROR: kubectl not installed" >&2; exit 1; }
    kubectl cluster-info >/dev/null 2>&1 || { echo "ERROR: cluster unreachable; check kubeconfig" >&2; exit 1; }
    [[ -f "$GLOBAL_SECRETS" && -n "$(_yaml_get "$GLOBAL_SECRETS" global.secrets.postgres.adminPassword)" ]] || {
        echo "ERROR: $SECRETS_FILE is missing, in the old format, or not generated (global.secrets.postgres.adminPassword is empty); run deploy/generate_secrets.sh from $INSTANCE_DIR." >&2
        exit 1
    }
    test -f "$CLOUD_VALUES" || { echo "ERROR: $CLOUD_VALUES not found; run deploy/provision_infra.sh <aws|azure>, or copy it from deploy/template and fill it in." >&2; exit 1; }
    for _rel in monitoring common-services; do   # these two carry the storage class / Postgres switch
        [[ -f "$INSTANCE_DIR/$_rel-overrides.yaml" ]] || echo "WARNING: $INSTANCE_DIR/$_rel-overrides.yaml is missing; copy it from the template or its settings fall back to chart defaults." >&2
    done
    [[ -n "$(_yaml_get "$CLOUD_VALUES" global.s3.bucket)$(_yaml_get "$CLOUD_VALUES" global.cloud.azure.storage.container)" ]] || {  # the template copy ships empty
        echo "ERROR: global.s3.bucket (AWS) or global.cloud.azure.storage.container (Azure) is empty in $CLOUD_VALUES; run deploy/provision_infra.sh <aws|azure>, or fill it in by hand." >&2
        exit 1
    }
    _sc="$(_yaml_get "$INSTANCE_DIR/monitoring-overrides.yaml" _storage_class 2>/dev/null || true)"; _sc="${_sc##* }"  # drop the YAML anchor
    if [[ -n "$_sc" ]] && ! kubectl get storageclass "$_sc" >/dev/null 2>&1; then
        echo "WARNING: StorageClass \"$_sc\" (_storage_class in monitoring-overrides.yaml) is not in the cluster; monitoring volumes would stay Pending (AKS: managed-csi-premium)." >&2
    fi
    echo "context : $(kubectl config current-context)"
    echo "secrets : $SECRETS_FILE"
    echo "cloud   : $CLOUD_VALUES"
    echo "config  : $GLOBAL_VALUES (user-edited non-secret config)"
}

# helm lint every chart.
function lint() {
    helm lint "$MON_DIR"
    helm lint "$CS_DIR"
    helm lint "$NOTIF_DIR"
    helm lint "$SIGNALS_DIR"
    helm lint "$SEARCH_DIR"
    # Keycloak guards its secrets the same way the aggregator does, AND requires a
    # realm name with no literal default (the realm is per-instance). Static
    # renders have neither, so supply both.
    helm lint "$KC_DIR" --set global.existingSecret=lint-only --set global.keycloakRealm=lint-only
    # Realm content invariants — no localhost redirects, no test users, org_owner
    # present, all 7 clients, gate scoped to the portal. See scripts/assert-realm.sh.
    bash "$REPO_ROOT/scripts/assert-realm.sh"
    # Shell invariants that `bash -n` cannot see — currently a commented-out flag
    # parked inside a `\`-continued command, which silently truncates that command's
    # arguments. Checks the shared scripts AND this env's own deploy_services.sh.
    bash "$REPO_ROOT/scripts/assert-shell.sh"
    # Placeholder existingSecret skips the secret guard; lint only logs (not fails) on the missing fetched config.
    helm lint "$AGG_DIR" --set global.existingSecret=lint-only
    # Dummies for the chart's required values so lint runs without creds.
    helm lint "$CM_DIR" \
        --set global.enabled=true \
        --set global.database.host=lint-only --set global.database.password=lint-only \
        --set app.database.admin.password=lint-only \
        --set app.secrets.SESSION_SECRET=lint-only --set app.secrets.CRON_SECRET=lint-only
    helm lint "$S3E_DIR"
    helm lint "$SB_DIR"
    helm lint "$ESO_DIR"
    helm lint "$BAO_DIR"
    # Same secret guard as the aggregator: no real registry password at lint time.
    helm lint "$EX_DIR" --set global.existingSecret=lint-only -f "$GLOBAL_IMAGES" \
        --set global.exchange.exchangeId=lint-only.invalid \
        --set exchange-frontdoor.toolbox.image.tag=lint-only
}

# helm --dry-run every chart against the current cluster (renders + server-side checks,
# installs nothing). Runs preflight first.
function dry_run() {
    preflight
    use_app_configs
    local pinnacle_args=""
    [[ -f "$PINNACLE_TEMPLATES" ]] && pinnacle_args="-f $PINNACLE_TEMPLATES"
    helm upgrade --install "$MON_REL" "$MON_DIR" -n "$MON_NS" --create-namespace \
        -f "$GLOBAL_VALUES" ${OV_MONITORING:+-f "$OV_MONITORING"} -f "$GLOBAL_SECRETS" --dry-run --hide-secret
    helm upgrade --install "$CS_REL" "$CS_DIR" -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_COMMON_SERVICES:+-f "$OV_COMMON_SERVICES"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$KC_REL" "$KC_DIR" -n "$KC_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_KEYCLOAK:+-f "$OV_KEYCLOAK"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_NOTIFICATION_SERVICE:+-f "$OV_NOTIFICATION_SERVICE"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $pinnacle_args $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$SEARCH_REL" "$SEARCH_DIR" -n "$SEARCH_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SEARCH:+-f "$OV_SEARCH"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$AGG_REL" "$AGG_DIR" -n "$AGG_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_AGGREGATOR:+-f "$OV_AGGREGATOR"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$CM_REL" "$CM_DIR" -n "$CM_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_CAMPAIGN_MANAGER:+-f "$OV_CAMPAIGN_MANAGER"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$S3E_REL" "$S3E_DIR" -n "$S3E_NS" --create-namespace \
        -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_S3_EXPORT:+-f "$OV_S3_EXPORT"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    helm upgrade --install "$SB_REL" "$SB_DIR" -n "$SB_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SUNBIRD_RC:+-f "$OV_SUNBIRD_RC"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    if _exchange_enabled; then
        helm upgrade --install "$ESO_REL" "$ESO_DIR" -n "$ESO_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_EXTERNAL_SECRETS:+-f "$OV_EXTERNAL_SECRETS"} $EXTRA_HELM_ARGS --dry-run --hide-secret
        # Server-side checks need the SecretStore CRD, i.e. external-secrets installed.
        helm upgrade --install "$BAO_REL" "$BAO_DIR" -n "$BAO_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_OPENBAO:+-f "$OV_OPENBAO"} $EXTRA_HELM_ARGS --dry-run --hide-secret
        helm upgrade --install "$EX_REL" "$EX_DIR" -n "$EX_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_EXCHANGE:+-f "$OV_EXCHANGE"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
    fi
}

# helm --dry-run of signals alone, with the deploy's file layering: CI can't render signals (needs fetched
# schemas) and dry_run stops at the first failing chart.
function dry_run_signals() {
    preflight
    use_app_configs
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS" $EXTRA_HELM_ARGS --dry-run --hide-secret
}

# True when $1 is set to something other than 0/false/no.
function _truthy() { local v; v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]'); [[ -n "$v" && ! "$v" =~ ^(0|false|no|n)$ ]]; }

# Stops when the kube context is not this instance's cluster (<name>-<environment>-cluster in infra.yaml); ALLOW_CONTEXT_MISMATCH=1 skips it.
function _check_context() {
    local infra="$INSTANCE_DIR/infra.yaml" want cur clu
    [[ -f "$infra" ]] || return 0
    want="$(_yaml_get "$infra" name)-$(_yaml_get "$infra" environment)-cluster"
    [[ "$want" != "--cluster" ]] || return 0
    cur="$(kubectl config current-context 2>/dev/null || true)"
    clu="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null || true)"
    [[ "$cur $clu" == *"$want"* ]] && return 0
    if _truthy "${ALLOW_CONTEXT_MISMATCH:-}"; then echo "WARNING: kube context '$cur' is not $want; continuing (ALLOW_CONTEXT_MISMATCH)" >&2; return 0; fi
    echo "ERROR: kube context '$cur' is not this instance's cluster ($want from $infra). Switch context, or set ALLOW_CONTEXT_MISMATCH=1 if the cluster is named differently." >&2
    exit 1
}

# Asks before an uninstall/delete function runs; AUTO_APPROVE=1 skips the question.
function _confirm_destructive() {
    echo "About to run '$1' on kube context: $(kubectl config current-context 2>/dev/null || echo unknown)"
    echo "This uninstalls releases and deletes namespaces, including their volumes."
    _truthy "${AUTO_APPROVE:-}" && return 0
    local ans; read -r -p "Type yes to continue: " ans
    [[ "$ans" == "yes" ]] || { echo "Aborted" >&2; exit 1; }
}

# ─── dispatcher ──────────────────────────────────────────────────────────────
function invoke_functions() {
    local func args
    while [[ $# -gt 0 ]]; do
        func="$1"; shift; args=()
        # Only create_image_pull_secret takes arguments: the words up to the next function name.
        if [[ "$func" == "create_image_pull_secret" ]]; then
            while [[ $# -gt 0 ]] && ! declare -F "$1" >/dev/null; do args+=("$1"); shift; done
        fi
        declare -F "$func" >/dev/null && [[ "$func" != _* ]] || { echo "ERROR: unknown function '$func'" >&2; exit 2; }
        case "$func" in
            deploy_*|destroy_*|cleanup_*|dry_run*|preflight|fix_acme_issuer_uri|create_namespaces*|create_image_pull_secret|create_openbao_unseal_key|configure_openbao|configure_exchange_vault) _check_context ;;
        esac
        case "$func" in destroy_*|cleanup_*) _confirm_destructive "$func" ;; esac
        "$func" ${args[@]+"${args[@]}"}
    done
}

if [ $# -eq 0 ]; then
    echo "Usage: deploy/deploy_services.sh <function>... (e.g. deploy_all_services, deploy_signals, lint, dry_run, fetch_app_configs)" >&2
    exit 2
fi
invoke_functions "$@"
