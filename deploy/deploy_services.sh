#!/bin/bash
# Deploys the services (helm) for one instance. Needs INSTANCE_DIR (the instance folder): export INSTANCE_DIR=deploy/<instance>; deploy/deploy_services.sh <function>...
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -n "${INSTANCE_DIR:-}" ]] || { echo "ERROR: INSTANCE_DIR is not set; export INSTANCE_DIR=deploy/<instance>" >&2; exit 1; }
[[ -d "$INSTANCE_DIR" ]] || { echo "ERROR: INSTANCE_DIR=$INSTANCE_DIR is not a folder" >&2; exit 1; }
INSTANCE_DIR="$(cd "$INSTANCE_DIR" && pwd)"  # the instance's settings folder
[[ -f "$INSTANCE_DIR/global-values.yaml" ]] || { echo "ERROR: no global-values.yaml in $INSTANCE_DIR; INSTANCE_DIR must be an instance folder" >&2; exit 1; }

# Per-chart values files produced by opentofu (modules/output-file). Each holds
# its chart's overrides at ROOT level, so a single `-f` feeds helm directly —
# no slicing/yq projection needed.
# Generated credential file — secrets only; shared by all charts.
GLOBAL_SECRETS="${GLOBAL_SECRETS:-$INSTANCE_DIR/global-secrets.yaml}"
# Generated cloud infra file — S3 bucket/region + IRSA ARN; non-secret but
# generated (depends on provisioned resources).
CLOUD_VALUES="${CLOUD_VALUES:-$INSTANCE_DIR/cloud-values.yaml}"
# Non-sensitive config passed directly to Helm via -f (keys match chart schemas).
GLOBAL_VALUES="${GLOBAL_VALUES:-$INSTANCE_DIR/global-values.yaml}"
# Optional, per instance, gitignored: Pinnacle event-template rows; layered on the notification-service release when present.
PINNACLE_TEMPLATES="${PINNACLE_TEMPLATES:-$INSTANCE_DIR/pinnacle-templates.yaml}"
# App configs (schemas, consent, email/SMS copy, college lists, aggregator config): the saved copy; settings are app_configs in global-values.yaml.
APP_CONFIGS_DIR="$INSTANCE_DIR/app-configs"
# Optional per-release settings: OV_<RELEASE> = <env>/<release>-overrides.yaml when present, passed right after global-values.yaml.
for _rel in monitoring common-services keycloak notification-service signals search aggregator campaign-manager s3-export; do
    _var="OV_$(tr 'a-z-' 'A-Z_' <<<"$_rel")"; printf -v "$_var" '%s' ""
    if [[ -f "$INSTANCE_DIR/$_rel-overrides.yaml" ]]; then printf -v "$_var" '%s' "$INSTANCE_DIR/$_rel-overrides.yaml"; fi
done


# ── Storage ───────────────────────────────────────────────────────────────────
# The cluster-default StorageClass (set by provision_infra.sh); monitoring's class is set in monitoring-overrides.yaml.
STORAGE_CLASS_TYPE="${STORAGE_CLASS_TYPE:-gp3}"

# Extra helm args appended to every app-chart upgrade, AFTER all the -f overlays,
# so they win. This is the hook CI deployments use to override individual image
# tags without editing global-images.yaml:
#   EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" deploy/deploy_services.sh deploy_signals
# Anything not named keeps the tag pinned in global-images.yaml, and the override
# lasts only for that run.
#
# The ${VAR:-} default is load-bearing: this script runs under `set -u`, so a
# bare $EXTRA_HELM_ARGS would abort every deploy with "unbound variable".
#
# The key is the SUBCHART ALIAS, not the service name — see helm/*/Chart.yaml.
# Notably aggregator's api is aliased `aggregator-api` so it does not collide
# with signals' `api` in the shared global-images.yaml.
#
# Applied to the four APP charts only — deploy_monitoring is deliberately
# excluded because it takes no -f "$GLOBAL_IMAGES", so it has no pinned tag to
# override. Adding it there would suggest an override that cannot take effect.
#
# In deploy_aggregator this sits AFTER the two --set global.networkSource.*
# flags, so it can override those too; helm takes the last --set for a key.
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

# Resource overrides (replica counts, HPA, PDB, container resources) — shared across environments.
# Edit helm/global-resources.yaml to change settings across all environments.
GLOBAL_RESOURCES="$REPO_ROOT/helm/global-resources.yaml"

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
    local sf="$INSTANCE_DIR/secrets.yaml" secrets="" ns strict=$(( $# > 0 )) missing=()
    if [[ -f "$sf" ]]; then
        if grep -q '^sops:' "$sf"; then secrets=$(sops -d "$sf"); else secrets=$(cat "$sf"); fi
    fi
    local user="${1:-$(yaml_scalar ghcr_username <<<"$secrets")}"
    local pat="${2:-$(yaml_scalar ghcr_pat <<<"$secrets")}"
    [[ "$user" != UPDATE_THIS_VALUE ]] || user=""
    [[ "$pat" != UPDATE_THIS_VALUE ]] || pat=""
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
        kubectl create secret docker-registry "$name" \
            --docker-server=ghcr.io --docker-username="$user" --docker-password="$pat" \
            -n "$ns" --dry-run=client -o yaml | kubectl apply -f -
    done
}

# Both, in order. Kept because deploy_all_services and the runbooks call it.
function create_namespaces_and_secrets() {
    create_namespaces
    create_image_pull_secret
}

# ═══ helm: deploy individual services ═════════════════════════════════════════
# Each helm upgrade layers the chart's own values.yaml first, then the
# opentofu-generated per-chart overlay (-f order = precedence). The overlay
# already holds values at root level, so it feeds helm directly — no slicing.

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

# Same Helm limitation as Kong (see apply_kong_crds below): CRDs vendored inside
# a subchart (kube-prometheus-stack's charts/crds/) are laid down by Helm ONLY
# on first install, never on upgrade. Bumping kube-prometheus-stack across a
# CRD-bearing version (e.g. 65.1.1 -> 88.5.2, operator 0.77.1 -> 0.93.1) then
# leaves an existing cluster's CRDs behind: the apiserver silently PRUNES any
# field the old CRD schema doesn't know about on a structural CRD, with no
# error — pods stay Ready, new spec fields just don't take effect.
#
# The chart's own opt-in remedy (`crds.upgradeJob.enabled`) is marked preview
# upstream; applying the manifests directly, same as Kong, avoids taking a
# dependency on that. MUST be --server-side: a plain `kubectl apply` writes a
# client-side last-applied-configuration annotation capped at 256 KB, and
# crd-prometheuses.yaml / crd-alertmanagers.yaml alone are 833 KB / 621 KB.
#
# NOT vendored as a committed helm/monitoring/crds/ directory the way Kong's
# is: Helm bundles a chart's own top-level crds/ into the packaged Chart
# object, which is what gets stored (gzipped) in the release Secret — kube-
# prometheus-stack's ~4.3 MB of CRDs pushed that Secret past etcd's 1 MiB
# object limit on the very first upgrade attempt (`Too long: may not be more
# than 1048576 bytes`). Extracted straight out of the already-vendored
# charts/kube-prometheus-stack-*.tgz into a throwaway tempdir instead, so
# nothing new is committed and nothing new is bundled into the release.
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
# Postgres and Redis name no StorageClass of their own, so their PVCs bind to the
# cluster default. That default is set once at cluster creation by
# `provision_infra.sh <cloud> default_sc`, NOT here — run it if PVCs come
# up Pending on a cluster that never had one.
function deploy_common_services() {
    apply_kong_crds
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

# Kong's CRDs ship inside the vendored subchart (charts/kong/crds/), but Helm
# installs CRDs ONLY from the top-level chart's crds/ dir and ONLY on first
# install — never from a subchart, never on upgrade. So a plain `helm upgrade`
# of an existing release will NOT lay down (or update) the Kong CRDs, and the
# ingress controller then crash-watches missing KongClusterPlugin/KongPlugin
# kinds. Apply them explicitly here (idempotent, server-side) before every
# common-services deploy. Source of truth: helm/common-services/crds/.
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
        printf '%s=%s\n' "${k#_}" "$(grep -E "^$k:" "$GLOBAL_VALUES" | sed -E "s/^$k:[^\"]*\"([^\"]*)\".*/\1/" | head -n1)"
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
    h="$REPO_ROOT/helm"
    rm -f "$h"/signals/charts/api/files/networks/*.json "$h"/signals/charts/api/files/consent/*.json \
          "$h"/notification-service/charts/notification-service/files/catalogue/ns-catalogue.json \
          "$h"/signals/charts/ui/files/reference/*.json "$h"/aggregator/charts/web/files/reference/*.json \
          "$h"/aggregator/files/consent/consent.json "$h"/aggregator/files/network-config/aggregator.config.yaml
    rm -rf "$h"/signals/charts/api/files/messages "$h"/signals/charts/api/files/sms
    [[ -f "$h/signals/charts/notification-service/Chart.yaml" ]] || rm -rf "$h/signals/charts/notification-service"  # leftover catalogue dir; helm reads it as a broken subchart
    cp -R "$APP_CONFIGS_DIR/signals" "$APP_CONFIGS_DIR/notification-service" "$APP_CONFIGS_DIR/aggregator" "$h/"
    mkdir -p "$h/search/charts/search/files/networks"  # search indexes the same network schemas
    rm -f "$h"/search/charts/search/files/networks/*.json
    cp "$h"/signals/charts/api/files/networks/*.json "$h/search/charts/search/files/networks/"
    echo "App configs: $(grep '^schemas=' "$APP_CONFIGS_DIR/SOURCE")"
    APP_CONFIGS_APPLIED=1
}

# Shared Keycloak — its OWN release, in the common-services namespace.
#
# WHY A SEPARATE RELEASE and not a subchart of common-services: the `keycloak`
# database is created by common-services' postgres-bootstrap-job, which is a
# post-install HOOK (weight 0). Helm with --wait installs main resources, waits
# for them to be Ready, and only THEN runs post-install hooks. A Keycloak
# Deployment inside that release would crash-loop on the missing database while
# the hook that creates it never runs — the release deadlocks and times out.
# Keeping it a later release means the database already exists by the time
# Keycloak starts. Do not "simplify" this back into common-services.
#
# Must run AFTER deploy_common_services and BEFORE deploy_signals: signals' api
# asserts its Keycloak config at boot once AUTH_PROVIDER=keycloak.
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
    echo -e "\nDeploying notification-service"
    use_app_configs
    local args=(-f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_NOTIFICATION_SERVICE:+-f "$OV_NOTIFICATION_SERVICE"} -f "$CLOUD_VALUES" -f "$GLOBAL_SECRETS")
    [[ -f "$PINNACLE_TEMPLATES" ]] && args+=(-f "$PINNACLE_TEMPLATES")
    # A pod in this release pulls a private image: its namespace needs the pull secret.
    if helm template "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" "${args[@]}" $EXTRA_HELM_ARGS | grep -q '^ *imagePullSecrets:'; then create_image_pull_secret "" "" "$NOTIF_NS"; fi
    helm upgrade --install "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" --create-namespace "${args[@]}" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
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

# Roll the workloads that subPath-mount the {release}-network-config /
# {release}-consent ConfigMaps, so a config-only change takes effect. Safe to re-run.
#
# Non-fatal by design: this runs under `set -euo pipefail` as the last statement in
# deploy_aggregator, so propagating a slow rollout would abort deploy_all_services
# and skip the steps after it (fix_acme_issuer_uri). Failures warn and return 0.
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

# ═══ helm: deploy everything ══════════════════════════════════════════════════
# 3) Full stack, in dependency order: namespaces+secrets → common-services →
#    keycloak → notification-service → signals → search → aggregator → campaign-manager.
function deploy_all_services() {
    preflight
    create_namespaces_and_secrets
    deploy_monitoring
    deploy_common_services
    deploy_keycloak
    deploy_notification_service
    deploy_signals
    deploy_search
    deploy_aggregator
    deploy_campaign_manager
    fix_acme_issuer_uri
    echo -e "\n✔ all releases deployed: monitoring, common-services, keycloak, notification-service, signals, search, aggregator, campaign-manager"
}

# cert-manager v1.20.2 bug (cert-manager/cert-manager#7846): the controller
# never persists status.acme.uri on the ClusterIssuer, which triggers a ~2s
# "Re-checking ACME account registration" loop. Orders/challenges signed during
# that churn fail with "No Key ID in JWS header" / "Account not found" and
# certificates stay READY=False. Until an upstream fix ships (v1.20.2 is the
# latest stable as of 2026-06), recover the account URI from any challenge URL
# (boulder embeds the account id: /acme/chall/<acct>/...) and patch it into the
# issuer status, then clear the poisoned cert chains so they reissue cleanly.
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

# Remove ONLY the keycloak release. It shares the common-services namespace, so
# this must NOT delete the namespace — that would take Postgres/Redis/Kong with it.
#
# DANGER: uninstalling Keycloak does not drop the `keycloak` database, so users
# survive a re-install. Deleting the common-services NAMESPACE does destroy it,
# and that now wipes identity for BOTH DPGs, not just the aggregator.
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

# cert-manager CRDs carry a "keep" resource policy, so helm uninstall leaves
# them (and every Certificate/Issuer/Order/Challenge CR) behind. The
# ClusterIssuer is a helm hook resource, so it also survives uninstall —
# carrying stale ACME status that bricks the issuer on the next install
# ("no registrations with public key"). Wipe everything cert-manager owns.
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

function destroy_signals() {
    echo -e "\nDestroying signals"
    helm uninstall "$SIGNALS_REL" -n "$SIGNALS_NS" || true
    kubectl delete namespace "$SIGNALS_NS" --wait=true --timeout=120s || true
}

# ═══ helm: cleanup everything ═════════════════════════════════════════════════
# 5) Tear down everything in reverse dependency order.
function cleanup_all_services() {
    destroy_aggregator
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
    for f in "$GLOBAL_SECRETS" "$CLOUD_VALUES"; do
        test -f "$f" || {
            echo "ERROR: values file not found: $f" >&2
            echo "       Run deploy/provision_infra.sh aws from $INSTANCE_DIR first." >&2
            exit 1
        }
    done
    for _rel in monitoring common-services; do   # these two carry the storage class / Postgres switch
        [[ -f "$INSTANCE_DIR/$_rel-overrides.yaml" ]] || echo "WARNING: $INSTANCE_DIR/$_rel-overrides.yaml is missing; copy it from the template or its settings fall back to chart defaults." >&2
    done
    grep -Eq '^[[:space:]]+bucket:[[:space:]]*("[^"]+"|[^"#[:space:]]+)' "$CLOUD_VALUES" || {  # the template copy ships empty
        echo "ERROR: global.s3.bucket is empty in $CLOUD_VALUES; run deploy/provision_infra.sh aws, or fill it in by hand." >&2
        exit 1
    }
    echo "context : $(kubectl config current-context)"
    echo "secrets : $GLOBAL_SECRETS"
    echo "cloud   : $CLOUD_VALUES"
    echo "config  : $GLOBAL_VALUES (user-edited non-secret config)"
}

# helm lint all 6 charts.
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
    # Aggregator secrets are guarded (aggregator.requireSecret fails the render on
    # empty / `change-me` placeholders). A bare `helm lint` has no real creds, so
    # point it at a placeholder existingSecret to skip the secret block — a real
    # deploy still validates its actual values from global-secrets.yaml.
    # NOTE: no networkConfigDelivery override needed here. The network-config
    # template's `fail` fires when the fetched aggregator.config.yaml is absent, but
    # `helm lint` only logs it as [INFO] and still exits 0 — unlike `helm template`,
    # which errors (hence the flag in .github/workflows/ci.yml's template step).
    helm lint "$AGG_DIR" --set global.existingSecret=lint-only
    # Dummies for the chart's required values so lint runs without creds.
    helm lint "$CM_DIR" \
        --set global.enabled=true \
        --set global.database.host=lint-only --set global.database.password=lint-only \
        --set app.database.admin.password=lint-only \
        --set app.secrets.SESSION_SECRET=lint-only --set app.secrets.CRON_SECRET=lint-only
    helm lint "$S3E_DIR"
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
}

# helm --dry-run ONLY signals, with the same -f layering as deploy_signals.
# Installs nothing. Two reasons this exists next to `dry_run`:
#   - CI can only `helm lint` signals (its `helm template` needs the network
#     schemas use_app_configs puts in place at deploy time), so a full render of
#     this chart is never validated automatically — only here.
#   - `dry_run` walks all 6 charts and stops at the first failure, so an
#     unrelated break in monitoring/common-services hides signals entirely.
# Unlike `lint`, this loads the env values files, so it catches YAML anchor and
# values-layering breakage that lint cannot see.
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
        case "$func" in
            deploy_*|destroy_*|cleanup_*|dry_run*|preflight|fix_acme_issuer_uri|create_namespaces*|create_image_pull_secret) _check_context ;;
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
