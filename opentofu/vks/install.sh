#!/bin/bash
set -euo pipefail

# ─── path discovery ──────────────────────────────────────────────────────────
# install.sh lives at opentofu/vks/install.sh — shared across every environment,
# NOT copied into each one like opentofu/aws/<env>/install.sh. SCRIPT_DIR is
# where this script itself lives; REPO_ROOT is two levels above it.
# Helm-only: TCL/ALIMCO provisions the VKS cluster itself, not this repo — there
# is no terraform/terragrunt step here, unlike opentofu/aws/<env>.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Which opentofu/vks/<name>/ to use is NOT inferred from $(pwd) and not passed
# on the command line — every function below resolves it from the SAME place,
# so `bash install.sh <any function>` behaves identically no matter which
# directory you run it from. Precedence: explicit ENV_DIR override (escape
# hatch, e.g. for CI) > opentofu/vks/.active-env (written by ../new-env.sh,
# gitignored — local to this checkout, never committed) > the hardcoded
# default "dev-cluster". Run ./new-env.sh once to create/switch environments
# instead of editing ENV_DIR or .active-env by hand.
ACTIVE_ENV_FILE="$SCRIPT_DIR/.active-env"
if [[ -z "${ENV_DIR:-}" ]]; then
    if [[ -f "$ACTIVE_ENV_FILE" ]]; then
        environment="$(cat "$ACTIVE_ENV_FILE")"
    else
        environment="dev-cluster"
    fi
    ENV_DIR="$SCRIPT_DIR/$environment"
else
    environment=$(basename "$ENV_DIR")
fi
export ENV_DIR

# Hand-filled, in place, in the environment directory (gitignored once that
# directory is named <client>-<env>-cluster — see opentofu/vks/*-cluster in
# .gitignore). ../new-env.sh ships these with placeholder/empty values
# already, stripped of the committed template/*.example.yaml suffix — there
# is no separate copy-and-rename step to do by hand.
# generate-passwords.sh fills the random values in GLOBAL_SECRETS; everything
# in GLOBAL_CLOUD_VALUES is hand-entered.
GLOBAL_SECRETS="${GLOBAL_SECRETS:-$ENV_DIR/global-secrets.yaml}"
GLOBAL_CLOUD_VALUES="${GLOBAL_CLOUD_VALUES:-$ENV_DIR/global-cloud-values.yaml}"
# Non-sensitive config passed directly to Helm via -f (keys match chart schemas).
GLOBAL_VALUES="${GLOBAL_VALUES:-$ENV_DIR/global-values.yaml}"
# Optional, per-env, gitignored — Pinnacle event-template rows (real DLT ids +
# approved SMS wording). Absent is the safe default: deploy_signals skips the
# -f and the chart's own `pinnacleTemplates: []` stands, so no event templates
# render. Not shipped by template/ — create it by hand only if this environment
# uses Pinnacle.
PINNACLE_TEMPLATES="${PINNACLE_TEMPLATES:-$ENV_DIR/pinnacle-templates.yaml}"

# Per-release settings: OV_<RELEASE> = <env>/<release>-overrides.yaml, passed right
# after global-values.yaml. Unlike deploy/deploy_services.sh's equivalent, a missing
# override file is NOT an error here — existing environment directories predate this
# split and still carry everything in one global-values.yaml, which must keep working.
# campaign-manager isn't listed: it already has its own standalone CM_VALUES file
# (hand-filled from helm/campaign-manager.yaml.example) instead of a global-values.yaml
# split. VKS has no sunbird-rc release at all.
for _rel in monitoring common-services keycloak notification-service signals search aggregator s3-export; do
    _var="OV_$(tr 'a-z-' 'A-Z_' <<<"$_rel")"; printf -v "$_var" '%s' ""
    [[ -f "$ENV_DIR/$_rel-overrides.yaml" ]] && printf -v "$_var" '%s' "$ENV_DIR/$_rel-overrides.yaml"
done

# Git ref the network/consent config is fetched from at deploy time from the
# unified schemas repo Blue-Dots-Economy/bluedots-schemas
# (scripts/fetch-configs.sh). Default main; pin to a tag/SHA to avoid config/code skew.
SIGNALS_DPG_REF="${SIGNALS_DPG_REF:-main}"
# Ref the aggregator consent doc is fetched from (same schemas repo,
# scripts/fetch-configs.sh aggregator). Default main; pin per env.
AGGREGATOR_DPG_REF="${AGGREGATOR_DPG_REF:-main}"
# Schemas repo the network.json + consent are fetched from. Passed to BOTH
# fetch-configs.sh (which downloads network.json for signals) and the aggregator
# chart (which builds AGGREGATOR_NETWORK_SOURCE from the same repo+ref, since the
# aggregator fetches network.json itself at boot rather than mounting it). Keeping
# one variable for both is what stops the two halves resolving different schemas.
SIGNALS_DPG_REPO="${SIGNALS_DPG_REPO:-Blue-Dots-Economy/bluedots-schemas}"

# ── Image pull credentials ────────────────────────────────────────────────────
# IMAGES_PUBLIC=true            public images; no ghcr-pull Secret is created and
#   the charts reference none. Two keys are cleared, not one: the Bitnami
#   postgresql subchart merges its own image.pullSecrets with the global instead
#   of deferring to it.
# IMAGES_PUBLIC=false (default) private images; GHCR_PAT is required and the
#   ghcr-pull Secret is written into each namespace.
# <env>/env.sh holds IMAGES_PUBLIC, GHCR_SERVER and GHCR_USER; exported values win.
[[ -f "$ENV_DIR/env.sh" ]] && source "$ENV_DIR/env.sh"
IMAGES_PUBLIC="${IMAGES_PUBLIC:-false}"

# Namespaces needing the `ghcr-pull` Secret even when IMAGES_PUBLIC=true, for the
# "one private image in an otherwise-public stack" case (the s3-export CronJob).
# IMAGES_PUBLIC=false would instead attach the secret to every pod in every
# namespace. Space-separated; empty = no-op. Pair it with a per-chart
# `imagePullSecrets` in <env>/global-values.yaml — the Secret alone does nothing.
PRIVATE_IMAGE_NAMESPACES="${PRIVATE_IMAGE_NAMESPACES:-}"

# ── Storage ───────────────────────────────────────────────────────────────────
# The StorageClass this environment runs on. apply_default_sc makes it the
# CLUSTER DEFAULT, which is what common-services' postgres/redis bind to — they
# name no class of their own — and deploy_monitoring pins its four PVCs to it.
# TCL's VKS ships its own provisioner class (NOT AWS gp3) — set this to whatever
# `kubectl get sc` shows on the jump node before the first deploy. No default is
# assumed here: a wrong guess would silently make an unusable class the cluster
# default and hang every PVC in every namespace.
STORAGE_CLASS_TYPE="${STORAGE_CLASS_TYPE:-}"

# Extra helm args appended to every app-chart upgrade, AFTER all the -f overlays,
# so they win. This is the hook CI deployments use to override individual image
# tags without editing global-images.yaml:
#   EXTRA_HELM_ARGS="--set api.image.tag=sha-abc1234" bash install.sh deploy_signals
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

IMAGE_PULL_HELM_ARGS=""
if [[ "$IMAGES_PUBLIC" == "true" ]]; then
    IMAGE_PULL_HELM_ARGS='--set-json global.imagePullSecrets=[] --set-json postgresql.image.pullSecrets=[]'
    # Loud: these --set-json flags beat any pull-secret value from a -f overlay, so
    # a PAT with IMAGES_PUBLIC=true would fail as ImagePullBackOff with no clue why.
    if [[ -n "${GHCR_PAT:-}" ]]; then
        echo "WARNING: GHCR_PAT is set but IMAGES_PUBLIC=true — the PAT is IGNORED." >&2
        echo "         No ghcr-pull Secret is created and the charts reference none." >&2
        echo "         For private images: export IMAGES_PUBLIC=false" >&2
    fi
fi
# Source of aggregator.config.yaml — INDEPENDENT of the schemas repo above, because
# canonical for that file is the aggregator-dpg config/ tree. All four parts are
# configurable; override any of them to repoint (e.g. at bluedots-schemas once it
# carries the file) with no chart change. Pin AGGREGATOR_CONFIG_REF for prod.
AGGREGATOR_CONFIG_REPO="${AGGREGATOR_CONFIG_REPO:-Blue-Dots-Economy/aggregator-dpg}"
AGGREGATOR_CONFIG_REF="${AGGREGATOR_CONFIG_REF:-main}"
AGGREGATOR_CONFIG_DIR="${AGGREGATOR_CONFIG_DIR-config}"
AGGREGATOR_CONFIG_FILE="${AGGREGATOR_CONFIG_FILE:-aggregator.config.yaml}"
# Source of the aggregator consent doc. Also aggregator-dpg, and separate from the
# config knobs above so the two can be pinned independently: the aggregator consent
# is an {"audiences":…} document, distinct from the schemas repo's signals consent.
AGGREGATOR_CONSENT_REPO="${AGGREGATOR_CONSENT_REPO:-Blue-Dots-Economy/aggregator-dpg}"
AGGREGATOR_CONSENT_REF="${AGGREGATOR_CONSENT_REF:-main}"
AGGREGATOR_CONSENT_DIR="${AGGREGATOR_CONSENT_DIR-config}"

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
NOTIF_REL="${NOTIF_REL:-notification-service}"
SEARCH_REL="${SEARCH_REL:-search}"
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

# Hand-filled from helm/campaign-manager.yaml.example (git-ignored).
CM_VALUES="${CM_VALUES:-$REPO_ROOT/helm/campaign-manager.yaml}"

# Resource overrides (replica counts, HPA, PDB, container resources) — shared across environments.
# Lives in the AWS path's template dir (develop's post-restructure layout moved it
# there from helm/global-resources.yaml); VKS reuses the same committed defaults
# rather than keeping a second copy. Edit deploy/template/global-resources.yaml to
# change settings across every environment, VKS included.
GLOBAL_RESOURCES="$REPO_ROOT/deploy/template/global-resources.yaml"

# Image overrides (repository, tag, pullPolicy) — lives per-environment so each
# deployment can pin its own image tags independently.
# Edit opentofu/vks/<env>-cluster/global-images.yaml to change image tags for this environment.
GLOBAL_IMAGES="${GLOBAL_IMAGES:-$ENV_DIR/global-images.yaml}"
# ${IMAGE_REGISTRY} in global-images.yaml is substituted into a temp copy; files without it are used as is.
if grep -q '\${IMAGE_REGISTRY}' "$GLOBAL_IMAGES" 2>/dev/null; then
    [[ "${IMAGE_REGISTRY:-}" =~ ^[A-Za-z0-9._:/-]+$ ]] || {
        echo "ERROR: IMAGE_REGISTRY must be <harbor-host>/<project> (set it in $ENV_DIR/env.sh)." >&2
        exit 1
    }
    GLOBAL_IMAGES_RENDERED="$(mktemp --suffix=.yaml)"
    trap 'rm -f "$GLOBAL_IMAGES_RENDERED"' EXIT
    sed "s|\${IMAGE_REGISTRY}|$IMAGE_REGISTRY|g" "$GLOBAL_IMAGES" > "$GLOBAL_IMAGES_RENDERED"
    GLOBAL_IMAGES="$GLOBAL_IMAGES_RENDERED"
fi

# ═══ config bootstrap ═════════════════════════════════════════════════════════
# Fills every random secret into GLOBAL_SECRETS (and re-syncs any hand-entered
# secrets.yaml values into it). Safe to re-run anytime — see generate-passwords.sh.
function generate_passwords() {
    bash "$SCRIPT_DIR/generate-passwords.sh" "$@"
}

# ═══ cluster: default StorageClass ════════════════════════════════════════════
# Make $STORAGE_CLASS_TYPE the cluster-default StorageClass (redis/postgres PVCs
# name no class). Adopts an existing class; never invents one — TCL's VKS
# provisioner is platform-specific and nothing here knows how to create it.
function apply_default_sc() {
    local sc="$STORAGE_CLASS_TYPE"

    if [[ -z "$sc" ]]; then
        echo "ERROR: STORAGE_CLASS_TYPE is not set." >&2
        echo "       Run \`kubectl get sc\` on the jump node, pick the platform's" >&2
        echo "       default-capable class, then: STORAGE_CLASS_TYPE=<name> bash install.sh apply_default_sc" >&2
        return 1
    fi

    if kubectl get sc "$sc" >/dev/null 2>&1; then
        echo -e "\nStorageClass \"$sc\" already exists -- marking it default (definition left untouched)"
    else
        echo "ERROR: StorageClass \"$sc\" (STORAGE_CLASS_TYPE) does not exist." >&2
        echo "       Create it on this platform first, or pick an existing one: kubectl get sc" >&2
        return 1
    fi

    kubectl patch storageclass "$sc" \
        -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

    # Demote every OTHER class still claiming default -- two defaults is an error
    # state in which the apiserver picks arbitrarily.
    local other
    for other in $(kubectl get sc \
        -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
        [[ "$other" == "$sc" ]] && continue
        echo "Demoting previous default StorageClass \"$other\""
        kubectl patch storageclass "$other" \
            -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'
    done
}

# ═══ helm: namespaces + image-pull secret ═════════════════════════════════════
# Create the 5 namespaces (common-services, notification-service, signals,
# search, aggregator) if missing. campaign-manager and s3-export create their
# own namespace separately — they're standalone, not part of deploy_all_services.
function create_namespaces() {
    echo -e "\nCreating namespaces: $CS_NS $NOTIF_NS $SIGNALS_NS $SEARCH_NS $AGG_NS"
    for ns in "$CS_NS" "$NOTIF_NS" "$SIGNALS_NS" "$SEARCH_NS" "$AGG_NS"; do
        kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
        # Some managed platforms bind a tenant's RBAC to namespaces carrying a
        # specific label, so an unlabelled namespace is created but unusable.
        # NAMESPACE_LABELS is a space-separated list of key=value pairs. Applied
        # on every run, not just on create, so a namespace made by hand or by the
        # platform team is corrected too.
        if [[ -n "${NAMESPACE_LABELS:-}" ]]; then
            # shellcheck disable=SC2086
            kubectl label ns "$ns" $NAMESPACE_LABELS --overwrite
        fi
    done
}

# Optional; create_campaign_manager_image_pull_secret calls it.
function create_campaign_manager_namespace() {
    echo -e "\nCreating namespace: $CM_NS"
    kubectl get ns "$CM_NS" >/dev/null 2>&1 || kubectl create ns "$CM_NS"
}

# Write/refresh the `ghcr-pull` docker-registry Secret in each namespace.
# No-op when IMAGES_PUBLIC=true. Never deletes an existing Secret.
#
# Usage:
#   GHCR_PAT=ghp_xxx bash install.sh create_image_pull_secret   # PAT via env
#   bash install.sh create_image_pull_secret                    # interactive prompt
function create_image_pull_secret() {
    if [[ "$IMAGES_PUBLIC" == "true" ]]; then
        echo -e "\nIMAGES_PUBLIC=true — skipping the ghcr-pull secret (images are public)."
        return 0
    fi

    echo -e "\nCreating ghcr-pull secret in each namespace"
    test -f "$SCRIPT_DIR/rotate-ghcr-pull.sh" || {
        echo "ERROR: $SCRIPT_DIR/rotate-ghcr-pull.sh missing"
        exit 1
    }
    bash "$SCRIPT_DIR/rotate-ghcr-pull.sh" "${GHCR_PAT:-}" "$CS_NS" "$NOTIF_NS" "$SIGNALS_NS" "$SEARCH_NS" "$AGG_NS"
}

# Write `ghcr-pull` into ONLY $PRIVATE_IMAGE_NAMESPACES. Deliberately ignores
# IMAGES_PUBLIC — that is the point: the global stays `true` so no other chart
# references a pull secret.
#
#   PRIVATE_IMAGE_NAMESPACES=signals GHCR_PAT=ghp_xxx \
#       bash install.sh create_private_image_pull_secret
function create_private_image_pull_secret() {
    if [[ -z "$PRIVATE_IMAGE_NAMESPACES" ]]; then
        echo -e "\nPRIVATE_IMAGE_NAMESPACES is empty — nothing to do."
        echo "  Set it to the namespace(s) whose pods pull a PRIVATE image, e.g."
        echo "    PRIVATE_IMAGE_NAMESPACES=\"$SIGNALS_NS\" bash install.sh create_private_image_pull_secret"
        return 0
    fi

    echo -e "\nCreating ghcr-pull secret in: $PRIVATE_IMAGE_NAMESPACES"
    test -f "$SCRIPT_DIR/rotate-ghcr-pull.sh" || {
        echo "ERROR: $SCRIPT_DIR/rotate-ghcr-pull.sh missing"
        exit 1
    }
    # Unquoted on purpose: the namespace list is space-separated and must word-split.
    # shellcheck disable=SC2086
    bash "$SCRIPT_DIR/rotate-ghcr-pull.sh" "${GHCR_PAT:-}" $PRIVATE_IMAGE_NAMESPACES

    echo "Reminder: the pod must also REFERENCE it — set the chart's own"
    echo "  imagePullSecrets in <env>/global-values.yaml, or it pulls anonymously."
}

# Write `ghcr-pull` into the campaign-manager namespace (created if missing).
#   GHCR_PAT=ghp_xxx bash install.sh create_campaign_manager_image_pull_secret
function create_campaign_manager_image_pull_secret() {
    create_campaign_manager_namespace
    echo -e "\nCreating ghcr-pull secret in: $CM_NS"
    test -f "$SCRIPT_DIR/rotate-ghcr-pull.sh" || {
        echo "ERROR: $SCRIPT_DIR/rotate-ghcr-pull.sh missing"
        exit 1
    }
    bash "$SCRIPT_DIR/rotate-ghcr-pull.sh" "${GHCR_PAT:-}" "$CM_NS"
    echo "Set <subchart>.imagePullSecret.private: true for each private campaign-manager image."
}

# Both, in order. Kept because deploy_all_services and the runbooks call it.
# The third is a no-op unless PRIVATE_IMAGE_NAMESPACES is set.
function create_namespaces_and_secrets() {
    create_namespaces
    create_image_pull_secret
    create_private_image_pull_secret
}

# ═══ helm: deploy individual services ═════════════════════════════════════════
# Each helm upgrade layers the chart's own values.yaml first, then the
# hand-filled per-env overlays (-f order = precedence). The overlay already
# holds values at root level, so it feeds helm directly — no slicing.

# Monitoring's PVCs name their class explicitly instead of inheriting the
# cluster default the way postgres/redis do.
#
# A FUNCTION, not inlined in deploy_monitoring, so dry_run's separate `helm
# upgrade --dry-run` for monitoring (below) renders the SAME flags rather than
# silently validating a manifest with no storageClassName on any of the four.
function _monitoring_sc_args() {
    local args="" p
    for p in prometheus.grafana.persistence.storageClassName \
             prometheus.prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.storageClassName \
             prometheus.alertmanager.alertmanagerSpec.storage.volumeClaimTemplate.spec.storageClassName \
             loki.singleBinary.persistence.storageClass; do
        args+=" --set $p=$STORAGE_CLASS_TYPE"
    done
    echo "$args"
}

# 2a-pre) monitoring (Prometheus + Alertmanager + Loki + Alloy + Grafana)
# Deployed before app charts so metrics and alerts are live from first deploy.
function deploy_monitoring() {
    apply_prometheus_crds
    local sc_args
    sc_args="$(_monitoring_sc_args)"

    echo -e "\nDeploying monitoring"
    helm upgrade --install "$MON_REL" "$MON_DIR" \
        -n "$MON_NS" --create-namespace \
        -f "$GLOBAL_VALUES" ${OV_MONITORING:+-f "$OV_MONITORING"} \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $sc_args \
        --wait --timeout 10m
}

# Same Helm limitation as Kong (see apply_kong_crds below): CRDs vendored inside
# a subchart (kube-prometheus-stack's charts/crds/) are laid down by Helm ONLY
# on first install, never on upgrade. Applying the manifests directly, server-side,
# avoids every upgrade silently pruning fields the old CRD schema doesn't know.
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

# 2a) common-services (Kong + cert-manager + ClusterIssuer + Postgres + Redis + MinIO)
# Postgres and Redis name no StorageClass of their own, so their PVCs bind to the
# cluster default. Set it once with `STORAGE_CLASS_TYPE=<name> bash install.sh
# apply_default_sc` before the first deploy_common_services.
function deploy_common_services() {
    #apply_kong_crds
    echo -e "\nDeploying common-services"
    helm upgrade --install "$CS_REL" "$CS_DIR" \
        -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_COMMON_SERVICES:+-f "$OV_COMMON_SERVICES"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

# Kong's CRDs ship inside the vendored subchart (charts/kong/crds/), but Helm
# installs CRDs ONLY from the top-level chart's crds/ dir and ONLY on first
# install — never from a subchart, never on upgrade. Apply them explicitly here
# (idempotent, server-side) before every common-services deploy, if enabled.
# Source of truth: helm/common-services/crds/.
function apply_kong_crds() {
    echo -e "\nApplying Kong CRDs (helm skips subchart/upgrade CRDs)"
    kubectl apply --server-side -f "$CS_DIR/crds/"
}

# ═══ cluster: TCL's shared Istio ingress ═══════════════════════════════════
# TCL's platform doesn't give Kong a public LoadBalancer — the only public
# entry point is TCL's own shared Envoy. These apply THIS environment's own
# Gateway/VirtualService/Certificate onto it: plain kubectl manifests, not
# Helm. opentofu/vks/istio/ is NOT per-environment-copied like template/ —
# one shared location, hand-edited in place with the real values for whichever
# environment you're deploying right now (hostnames/namespace/workload-label).
# Update it before running either of these — see the comments in each file.
ISTIO_DIR="${ISTIO_DIR:-$SCRIPT_DIR/istio}"

# Run FIRST, before apply_istio_certificate — and only after
# deploy_common_services, since the VirtualService's destination is Kong's
# Service. Nothing here depends on a certificate existing yet: the Gateway's
# HTTPS listener just logs a warning until one does.
function apply_istio_gateway() {
    echo -e "\nApplying ClusterIssuer + Gateway + VirtualService"
    kubectl apply -f "$ISTIO_DIR/01-clusterissuer.yaml"
    kubectl apply -f "$ISTIO_DIR/03-gateway.yaml"
    kubectl apply -f "$ISTIO_DIR/04-virtualservice.yaml"
    # Only if this environment turns on public pre-signed URLs for MinIO.
    [[ -f "$ISTIO_DIR/07-minio-s3-ingress.yaml" ]] && \
        kubectl apply -f "$ISTIO_DIR/07-minio-s3-ingress.yaml"
}

# Run AFTER apply_istio_gateway. cert-manager's HTTP-01 solver has to
# round-trip through the Gateway + VirtualService + Kong path applied above —
# applying this first just leaves the challenge stuck `pending` indefinitely,
# not erroring. See istio/02-certificate.yaml.
function apply_istio_certificate() {
    echo -e "\nApplying Certificate(s) — requires apply_istio_gateway + deploy_common_services already done"
    kubectl apply -f "$ISTIO_DIR/02-certificate.yaml"
    [[ -f "$ISTIO_DIR/06-storage-certificate.yaml" ]] && \
        kubectl apply -f "$ISTIO_DIR/06-storage-certificate.yaml"
    echo "Watch: kubectl get certificate -A"
}

# 2b) signals (api, ui, notification, match-score) — uses shared common-services DBs
# Fetch the served network's network.json + consent.json from the unified schemas
# repo bluedots-schemas (driven by _network/_brand in
# global-values.yaml) into the chart's files/ dir, where schemas-configmap.yaml
# renders them into the -schemas ConfigMap. Fetched fresh each deploy; not
# committed → can't drift.
function fetch_signals_configs() {
    bash "$REPO_ROOT/scripts/fetch-configs.sh" signals \
        --global-values "$GLOBAL_VALUES" \
        --repo "$SIGNALS_DPG_REPO" \
        --ref "$SIGNALS_DPG_REF"
}

# Fetch the aggregator consent (FULL doc, brand>network fallback) from the unified
# schemas repo bluedots-schemas into
# helm/aggregator/files/consent/consent.json, where consent-configmap.yaml renders
# it into the {release}-consent ConfigMap. Fetched fresh each deploy; not
# committed → can't drift.
function fetch_aggregator_configs() {
    bash "$REPO_ROOT/scripts/fetch-configs.sh" aggregator \
        --global-values "$GLOBAL_VALUES" \
        --ref "$AGGREGATOR_DPG_REF" \
        --config-repo "$AGGREGATOR_CONFIG_REPO" \
        --config-ref "$AGGREGATOR_CONFIG_REF" \
        --config-dir "$AGGREGATOR_CONFIG_DIR" \
        --config-file "$AGGREGATOR_CONFIG_FILE" \
        --consent-repo "$AGGREGATOR_CONSENT_REPO" \
        --consent-ref "$AGGREGATOR_CONSENT_REF" \
        --consent-dir "$AGGREGATOR_CONSENT_DIR"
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
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# Must run AFTER deploy_keycloak (bearer auth against the shared realm) and
# BEFORE deploy_signals (the signals-dpg CLAUDE.md strict deploy order).
function deploy_notification_service() {
    echo -e "\nDeploying notification-service"
    fetch_signals_configs   # also fetches the ns-catalogue.json this chart seeds from
    local pinnacle_args=""
    [[ -f "$PINNACLE_TEMPLATES" ]] && pinnacle_args="-f $PINNACLE_TEMPLATES"
    helm upgrade --install "$NOTIF_REL" "$NOTIF_DIR" \
        -n "$NOTIF_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_NOTIFICATION_SERVICE:+-f "$OV_NOTIFICATION_SERVICE"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $pinnacle_args \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

function deploy_signals() {
    echo -e "\nDeploying signals"
    # Re-fetches even though deploy_notification_service (which runs first in
    # deploy_all_services) already did — cheap/idempotent, and keeps `bash
    # install.sh deploy_signals` alone working without that earlier step.
    fetch_signals_configs
    # Layered only when the file exists, so an environment that has never set
    # up Pinnacle event templates deploys exactly as before.
    local pinnacle_args=""
    [[ -f "$PINNACLE_TEMPLATES" ]] && pinnacle_args="-f $PINNACLE_TEMPLATES"
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" \
        -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $pinnacle_args \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# After signals: the search worker needs the item_search table the signals migrate job creates.
function deploy_search() {
    echo -e "\nDeploying search"
    helm upgrade --install "$SEARCH_REL" "$SEARCH_DIR" \
        -n "$SEARCH_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_SEARCH:+-f "$OV_SEARCH"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# 2c) aggregator (web, api, worker, keycloak) — uses shared common-services DBs
function deploy_aggregator() {
    echo -e "\nDeploying aggregator"
    fetch_aggregator_configs
    # networkSource repo/ref passed here rather than pinned in global-values.yaml, so
    # the aggregator's network.json URL is built from the same repo+ref
    # fetch-configs.sh used for signals — one pin covers both halves.
    helm upgrade --install "$AGG_REL" "$AGG_DIR" \
        -n "$AGG_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_AGGREGATOR:+-f "$OV_AGGREGATOR"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        --set "global.networkSource.repo=$SIGNALS_DPG_REPO" \
        --set "global.networkSource.ref=$SIGNALS_DPG_REF" \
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
# and skip the steps after it. Failures warn and return 0.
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
        echo "    then re-run: bash install.sh restart_aggregator_config_consumers" >&2
    fi
    return 0
}

# 2d) campaign-manager — standalone, not part of deploy_all_services.
# Uses only $CM_VALUES; images are private, so it needs the ghcr-pull Secret.
function deploy_campaign_manager() {
    test -f "$CM_VALUES" || {
        echo "ERROR: values file not found: $CM_VALUES" >&2
        echo "       cp $REPO_ROOT/helm/campaign-manager.yaml.example $CM_VALUES and fill it in." >&2
        exit 1
    }
    kubectl get ns "$CM_NS" >/dev/null 2>&1 || kubectl create ns "$CM_NS"
    if ! kubectl -n "$CM_NS" get secret ghcr-pull >/dev/null 2>&1; then
        echo "WARNING: no ghcr-pull Secret in namespace $CM_NS — private images will fail with ImagePullBackOff." >&2
        echo "         PRIVATE_IMAGE_NAMESPACES=$CM_NS GHCR_PAT=ghp_xxx bash install.sh create_private_image_pull_secret" >&2
    fi

    echo -e "\nDeploying campaign-manager"
    helm upgrade --install "$CM_REL" "$CM_DIR" \
        -n "$CM_NS" --create-namespace \
        -f "$CM_VALUES" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# 2e) s3-export — standalone, like campaign-manager; not part of deploy_all_services.
function deploy_s3_exporter() {
    kubectl get ns "$S3E_NS" >/dev/null 2>&1 || kubectl create ns "$S3E_NS"
    if ! kubectl -n "$S3E_NS" get secret ghcr-pull >/dev/null 2>&1; then
        echo "WARNING: no ghcr-pull Secret in namespace $S3E_NS — private images will fail with ImagePullBackOff." >&2
        echo "         PRIVATE_IMAGE_NAMESPACES=$S3E_NS GHCR_PAT=ghp_xxx bash install.sh create_private_image_pull_secret" >&2
    fi

    echo -e "\nDeploying s3-export"
    helm upgrade --install "$S3E_REL" "$S3E_DIR" \
        -n "$S3E_NS" --create-namespace \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" ${OV_S3_EXPORT:+-f "$OV_S3_EXPORT"} \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

# ═══ helm: deploy everything ══════════════════════════════════════════════════
# 3) Full stack, in dependency order: namespaces+secrets → monitoring →
#    common-services → keycloak → notification-service → signals → search → aggregator.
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
    fix_acme_issuer_uri
    echo -e "\n✔ all releases deployed: monitoring, common-services, keycloak, notification-service, signals, search, aggregator"
}

# cert-manager v1.20.2 bug (cert-manager/cert-manager#7846): the controller
# never persists status.acme.uri on the ClusterIssuer, which triggers a ~2s
# "Re-checking ACME account registration" loop. Orders/challenges signed during
# that churn fail with "No Key ID in JWS header" / "Account not found" and
# certificates stay READY=False. Recover the account URI from any challenge URL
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
    for ns in "$SIGNALS_NS" "$AGG_NS"; do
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

function destroy_signals() {
    echo -e "\nDestroying signals"
    helm uninstall "$SIGNALS_REL" -n "$SIGNALS_NS" || true
    kubectl delete namespace "$SIGNALS_NS" --wait=true --timeout=120s || true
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

# ═══ helm: cleanup everything ═════════════════════════════════════════════════
# 5) Tear down all 7 in reverse dependency order.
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

# Verify tooling + cluster reachable + the generated/hand-filled values files exist.
function preflight() {
    command -v helm    >/dev/null || { echo "ERROR: helm not installed"    >&2; exit 1; }
    command -v kubectl >/dev/null || { echo "ERROR: kubectl not installed" >&2; exit 1; }
    kubectl cluster-info >/dev/null 2>&1 || { echo "ERROR: cluster unreachable; check kubeconfig" >&2; exit 1; }
    for f in "$GLOBAL_SECRETS" "$GLOBAL_CLOUD_VALUES"; do
        test -f "$f" || {
            echo "ERROR: values file not found: $f" >&2
            echo "       ./new-env.sh $environment ships it already — ENV_DIR ($ENV_DIR) is missing" >&2
            echo "       or was never created; re-run that, or check .active-env." >&2
            echo "       (bash install.sh generate_passwords fills the random passwords in global-secrets.yaml)." >&2
            exit 1
        }
    done
    echo "env     : $environment ($ENV_DIR)"
    echo "context : $(kubectl config current-context)"
    echo "secrets : $GLOBAL_SECRETS"
    echo "cloud   : $GLOBAL_CLOUD_VALUES"
    echo "config  : $GLOBAL_VALUES (user-edited non-secret config)"
}

# helm lint all 8 charts, same order as deploy_all_services.
function lint() {
    helm lint "$MON_DIR"
    helm lint "$CS_DIR"
    # Keycloak guards its secrets the same way the aggregator does, AND requires a
    # realm name with no literal default (the realm is per-instance). Static
    # renders have neither, so supply both.
    helm lint "$KC_DIR" --set global.existingSecret=lint-only --set global.keycloakRealm=lint-only
    # NOTE: `helm lint` never fails on a template's `fail` call (confirmed: exit 0
    # either way, here and on the KC_DIR/AGG_DIR lints above/below) — these --set
    # flags only quiet the noisy "Fail:"/"Missing required value:" log lines for a
    # cleaner run, same as the existing KC_DIR/AGG_DIR ones. They do NOT make lint
    # catch a missing required value; only `helm template`/`dry_run()` do that.
    helm lint "$NOTIF_DIR" --set notification-service.config.EMAIL_FROM_ADDRESS=lint-only@example.com
    helm lint "$SIGNALS_DIR"
    helm lint "$SEARCH_DIR" --set global.network=lint-only
    # Realm content invariants — no localhost redirects, no test users, org_owner
    # present, all 7 clients, gate scoped to the portal. See scripts/assert-realm.sh.
    bash "$REPO_ROOT/scripts/assert-realm.sh"
    # Shell invariants that `bash -n` cannot see. Checks the shared scripts AND
    # this env's own install.sh.
    bash "$REPO_ROOT/scripts/assert-shell.sh"
    # Aggregator secrets are guarded (aggregator.requireSecret fails the render on
    # empty / `change-me` placeholders). A bare `helm lint` has no real creds, so
    # point it at a placeholder existingSecret to skip the secret block — a real
    # deploy still validates its actual values from global-secrets.yaml.
    helm lint "$AGG_DIR" --set global.existingSecret=lint-only
    helm lint "$S3E_DIR"
}

# helm --dry-run all 5 charts against the current cluster (renders + server-side checks,
# installs nothing). Runs preflight first.
function dry_run() {
    preflight
    fetch_signals_configs
    fetch_aggregator_configs
    local mon_sc_args pinnacle_args=""
    mon_sc_args="$(_monitoring_sc_args)"
    [[ -f "$PINNACLE_TEMPLATES" ]] && pinnacle_args="-f $PINNACLE_TEMPLATES"
    helm upgrade --install "$MON_REL" "$MON_DIR" -n "$MON_NS" --create-namespace \
        -f "$GLOBAL_VALUES" ${OV_MONITORING:+-f "$OV_MONITORING"} -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $mon_sc_args --dry-run
    helm upgrade --install "$CS_REL" "$CS_DIR" -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_COMMON_SERVICES:+-f "$OV_COMMON_SERVICES"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$KC_REL" "$KC_DIR" -n "$KC_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_KEYCLOAK:+-f "$OV_KEYCLOAK"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$NOTIF_REL" "$NOTIF_DIR" -n "$NOTIF_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_NOTIFICATION_SERVICE:+-f "$OV_NOTIFICATION_SERVICE"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $pinnacle_args $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $pinnacle_args $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$SEARCH_REL" "$SEARCH_DIR" -n "$SEARCH_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SEARCH:+-f "$OV_SEARCH"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$AGG_REL" "$AGG_DIR" -n "$AGG_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_AGGREGATOR:+-f "$OV_AGGREGATOR"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$S3E_REL" "$S3E_DIR" -n "$S3E_NS" --create-namespace \
        -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_S3_EXPORT:+-f "$OV_S3_EXPORT"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
}

# helm --dry-run ONLY signals, with the same -f layering as deploy_signals.
# Installs nothing. Two reasons this exists next to `dry_run`:
#   - CI can only `helm lint` signals (its `helm template` needs the network
#     schemas fetch_signals_configs pulls at deploy time), so a full render of
#     this chart is never validated automatically — only here.
#   - `dry_run` walks all 5 charts and stops at the first failure, so an
#     unrelated break in monitoring/common-services hides signals entirely.
# Unlike `lint`, this loads the env values files, so it catches YAML anchor and
# values-layering breakage that lint cannot see.
function dry_run_signals() {
    preflight
    fetch_signals_configs
    local pinnacle_args=""
    [[ -f "$PINNACLE_TEMPLATES" ]] && pinnacle_args="-f $PINNACLE_TEMPLATES"
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" ${OV_SIGNALS:+-f "$OV_SIGNALS"} -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $pinnacle_args $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
}

# ─── dispatcher ──────────────────────────────────────────────────────────────
# ENV_DIR is resolved above from .active-env (or the "dev-cluster" default),
# not from $(pwd) — so `bash install.sh <function>` behaves the same no matter
# which directory you run it from. Catch the one mistake that model allows —
# the active/default environment was never created — with one clear error
# instead of a confusing failure deep inside a later helm/kubectl call.
function _check_env_dir() {
    [[ -f "$ENV_DIR/global-values.yaml" ]] || {
        echo "ERROR: $ENV_DIR doesn't look like an environment directory (no global-values.yaml)." >&2
        echo "       Run: ./new-env.sh $environment    (or ./new-env.sh <name> to use a different one)" >&2
        echo "       (or set ENV_DIR explicitly)." >&2
        exit 1
    }
}

function invoke_functions() {
    _check_env_dir
    for func in "$@"; do
        $func
    done
}

if [ $# -eq 0 ]; then
    echo "Usage: bash install.sh <function> [<function> ...]" >&2
    echo "e.g.   bash install.sh deploy_all_services   (or: preflight deploy_common_services)" >&2
    echo "Run from opentofu/vks/ — no need to cd into the environment directory." >&2
    echo "First time in a new environment:" >&2
    echo "  0. ./new-env.sh <client>-<env>-cluster      # creates it and marks it active" >&2
    echo "  1. bash install.sh generate_passwords       # fills global-secrets.yaml" >&2
    echo "  2. vim <client>-<env>-cluster/global-cloud-values.yaml   # fill it in by hand" >&2
    echo "  3. STORAGE_CLASS_TYPE=<name> bash install.sh apply_default_sc" >&2
    echo "  4. bash install.sh deploy_all_services" >&2
    exit 1
else
    invoke_functions "$@"
fi
