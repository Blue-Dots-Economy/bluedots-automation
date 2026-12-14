#!/bin/bash
set -euo pipefail

environment=$(basename "$(pwd)")

# ─── path discovery ──────────────────────────────────────────────────────────
# install.sh lives at opentofu/aws/<env>/install.sh; repo root is 3 levels up.
# All helm paths derive from here, so copying template/ → dev/ needs no edits.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

# Per-chart values files produced by opentofu (modules/output-file). Each holds
# its chart's overrides at ROOT level, so a single `-f` feeds helm directly —
# no slicing/yq projection needed.
# Generated credential file — secrets only; shared by all charts.
GLOBAL_SECRETS="${GLOBAL_SECRETS:-$SCRIPT_DIR/global-secrets.yaml}"
# Generated cloud infra file — S3 bucket/region + IRSA ARN; non-secret but
# generated (depends on provisioned resources).
GLOBAL_CLOUD_VALUES="${GLOBAL_CLOUD_VALUES:-$SCRIPT_DIR/global-cloud-values.yaml}"
# Non-sensitive config passed directly to Helm via -f (keys match chart schemas).
GLOBAL_VALUES="${GLOBAL_VALUES:-$SCRIPT_DIR/global-values.yaml}"

# Git ref the network/consent config is fetched from at deploy time from the
# unified schemas repo Blue-Dots-Economy/bluedots-schemas
# (scripts/fetch-configs.sh). Default main; pin to a tag/SHA for prod to avoid
# config/code skew.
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
# IMAGES_PUBLIC=true (default)  public images; no ghcr-pull Secret is created and
#   the charts reference none. Two keys are cleared, not one: the Bitnami
#   postgresql subchart merges its own image.pullSecrets with the global instead
#   of deferring to it.
# IMAGES_PUBLIC=false           private images; GHCR_PAT is required and the
#   ghcr-pull Secret is written into each namespace.
IMAGES_PUBLIC="${IMAGES_PUBLIC:-true}"

# Namespaces needing the `ghcr-pull` Secret even when IMAGES_PUBLIC=true, for the
# "one private image in an otherwise-public stack" case.
# IMAGES_PUBLIC=false would instead attach the secret to every pod in every
# namespace. Space-separated; empty = no-op. Pair it with a per-chart
# `imagePullSecrets` in <env>/global-values.yaml — the Secret alone does nothing.
PRIVATE_IMAGE_NAMESPACES="${PRIVATE_IMAGE_NAMESPACES:-}"

# ── Storage ───────────────────────────────────────────────────────────────────
# The StorageClass this environment runs on. apply_default_sc makes it the
# CLUSTER DEFAULT, which is what common-services' postgres/redis bind to — they
# name no class of their own — and deploy_monitoring pins its four PVCs to it.
# Change it here for a non-AWS platform, and create that class on the platform
# first: apply_default_sc adopts an existing class but refuses to invent one,
# since the only definition shipped here (gp3-sc.yaml) is AWS-specific.
STORAGE_CLASS_TYPE="${STORAGE_CLASS_TYPE:-gp3}"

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
    # Loud, because `true` is the DEFAULT and these --set-json flags beat any
    # pull-secret value from a -f overlay: exporting GHCR_PAT and expecting private
    # images to work would otherwise fail as ImagePullBackOff with no clue why.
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
AGG_NS="${AGG_NS:-aggregator}"
MON_NS="${MON_NS:-monitoring}"
CM_NS="${CM_NS:-campaign-manager}"
S3E_NS="${S3E_NS:-s3-export}"
# Exchange layer (on only when _exchange_enabled is true in global-values.yaml).
ESO_NS="${ESO_NS:-external-secrets}"
BAO_NS="${BAO_NS:-openbao}"
EX_NS="${EX_NS:-exchange}"
# Keycloak is a shared common service: its own RELEASE, but it lives in the
# common-services NAMESPACE (deliberate exception to the dir==ns convention).
KC_NS="${KC_NS:-$CS_NS}"

# Helm release names.
CS_REL="${CS_REL:-common-services}"
SIGNALS_REL="${SIGNALS_REL:-signals}"
AGG_REL="${AGG_REL:-aggregator}"
MON_REL="${MON_REL:-monitoring}"
KC_REL="${KC_REL:-keycloak}"
CM_REL="${CM_REL:-campaign-manager}"
S3E_REL="${S3E_REL:-s3-export}"
S3E_PULL_SECRET="${S3E_PULL_SECRET:-s3-export-pull}"
ESO_REL="${ESO_REL:-external-secrets}"
BAO_REL="${BAO_REL:-openbao}"
EX_REL="${EX_REL:-exchange}"

# Chart directories.
CS_DIR="$REPO_ROOT/helm/common-services"
SIGNALS_DIR="$REPO_ROOT/helm/signals"
AGG_DIR="$REPO_ROOT/helm/aggregator"
MON_DIR="$REPO_ROOT/helm/monitoring"
KC_DIR="$REPO_ROOT/helm/keycloak"
CM_DIR="$REPO_ROOT/helm/campaign-manager"
S3E_DIR="$REPO_ROOT/helm/s3-export"
ESO_DIR="$REPO_ROOT/helm/external-secrets"
BAO_DIR="$REPO_ROOT/helm/openbao"
EX_DIR="$REPO_ROOT/helm/exchange"

# OpenBao bring-up (scripts/openbao/). The pod name is pinned by the openbao
# chart (fullnameOverride). The unseal key and the init output (root token +
# recovery keys) are written OFF the cluster, under $HOME: move both into the
# password manager -- lose the unseal key and the store cannot be opened again.
OPENBAO_SCRIPTS="$REPO_ROOT/scripts/openbao"
OPENBAO_POD="${OPENBAO_POD:-openbao-0}"
OPENBAO_UNSEAL_KEY_FILE="${OPENBAO_UNSEAL_KEY_FILE:-$HOME/openbao-${environment}-unseal.key}"
OPENBAO_INIT_OUT="${OPENBAO_INIT_OUT:-$HOME/openbao-${environment}-init.json}"

# Resource overrides (replica counts, HPA, PDB, container resources) — shared across environments.
# Edit helm/global-resources.yaml to change settings across all environments.
GLOBAL_RESOURCES="$REPO_ROOT/helm/global-resources.yaml"

# Image overrides (repository, tag, pullPolicy) — lives per-environment so each
# deployment can pin its own image tags independently.
# Edit opentofu/aws/<env>/global-images.yaml to change image tags for this environment.
GLOBAL_IMAGES="${GLOBAL_IMAGES:-$SCRIPT_DIR/global-images.yaml}"

# ═══ terraform / cluster bootstrap ════════════════════════════════════════════

function create_tf_backend() {
    echo -e "Creating terraform state backend"
    bash create_tf_backend.sh
}

function backup_configs() {
    timestamp=$(date +%d%m%y_%H%M%S)
    echo -e "\nBackup existing kubeconfig if it exists"
    mkdir -p ~/.kube
    mv ~/.kube/config ~/.kube/config.$timestamp || true
    export KUBECONFIG=~/.kube/config
}

function plan_tf_resources() {
    source tf.sh
    echo -e "\nPlanning resources on AWS"
    terragrunt run --all init
    terragrunt run --all plan
}

function create_tf_resources() {
    source tf.sh
    echo -e "\nCreating resources on AWS"
    terragrunt run --all apply
}

# Run plan or apply for a single terragrunt module by directory name.
function _plan_tf_module() {
    local module="$1"
    source tf.sh
    echo -e "\nPlanning module: $module"
    ( cd "$module" && terragrunt init && terragrunt plan )
}

function _apply_tf_module() {
    local module="$1"
    source tf.sh
    echo -e "\nApplying module: $module"
    # Set AUTO_APPROVE=1 for non-interactive apply (CI / scripted runs).
    ( cd "$module" && terragrunt init -input=false && terragrunt apply -input=false ${AUTO_APPROVE:+-auto-approve} )
}

function _destroy_tf_module() {
    local module="$1"
    source tf.sh
    echo -e "\nDestroying module: $module"
    # Destroys ONLY this module's resources. Set AUTO_APPROVE=1 to skip the prompt.
    ( cd "$module" && terragrunt init -input=false && terragrunt destroy -input=false ${AUTO_APPROVE:+-auto-approve} )
}

function plan_tf_network()          { _plan_tf_module "network"; }
function plan_tf_eks()              { _plan_tf_module "eks"; }
function plan_tf_iam()              { _plan_tf_module "iam"; }
function plan_tf_storage()          { _plan_tf_module "storage"; }
function plan_tf_random_passwords() { _plan_tf_module "random_passwords"; }
function plan_tf_output_file()      { _plan_tf_module "output-file"; }
function plan_tf_rds()              { _plan_tf_module "rds"; }
function plan_tf_backup()           { _plan_tf_module "backup"; }
function plan_tf_pritunl()          { _plan_tf_module "pritunl"; }
function plan_tf_bastion()          { _plan_tf_module "bastion"; }

function apply_tf_network()          { _apply_tf_module "network"; }
function apply_tf_eks()              { _apply_tf_module "eks"; }
function apply_tf_iam()              { _apply_tf_module "iam"; }
function apply_tf_storage()          { _apply_tf_module "storage"; }
function apply_tf_random_passwords() { _apply_tf_module "random_passwords"; }
function apply_tf_output_file()      { _apply_tf_module "output-file"; }
function apply_tf_rds()              { _apply_tf_module "rds"; }
function apply_tf_backup()           { _apply_tf_module "backup"; }
function apply_tf_pritunl()          { _apply_tf_module "pritunl"; }
function apply_tf_bastion()          { _apply_tf_module "bastion"; }

function destroy_tf_pritunl()        { _destroy_tf_module "pritunl"; }
function destroy_tf_bastion()        { _destroy_tf_module "bastion"; }

# Make $STORAGE_CLASS_TYPE the CLUSTER-DEFAULT StorageClass. That default is what
# common-services' postgres/redis bind to -- they deliberately name no class of
# their own -- so this function is the only thing deciding which disks they get.
#
# It will ADOPT a class the platform already provides but never INVENT one under
# a new name: the only definition shipped here is gp3-sc.yaml, which is AWS-only
# (`provisioner: ebs.csi.aws.com`). Creating that under, say, a Tata/VKS class
# name would produce a cluster-default StorageClass that cannot provision
# anything, and because it is the DEFAULT the damage is not limited to our
# namespaces -- every PVC in the cluster that omits a class would hang Pending.
function apply_default_sc() {
    local sc="$STORAGE_CLASS_TYPE"

    if kubectl get sc "$sc" >/dev/null 2>&1; then
        echo -e "\nStorageClass \"$sc\" already exists -- marking it default (definition left untouched)"
    elif [[ "$sc" == "gp3" ]]; then
        echo -e "\nCreating AWS gp3 StorageClass"
        kubectl apply -f "$SCRIPT_DIR/gp3-sc.yaml"
    else
        echo "ERROR: StorageClass \"$sc\" (STORAGE_CLASS_TYPE in this script) does not exist." >&2
        echo "       Create it on this platform first -- the only class this repo can create is" >&2
        echo "       gp3 (provisioner ebs.csi.aws.com), which would not work under that name." >&2
        return 1
    fi

    kubectl patch storageclass "$sc" \
        -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

    # Demote every OTHER class still claiming default -- two defaults is an error
    # state in which the apiserver picks arbitrarily. Covers AWS's built-in gp2
    # and any default the target platform ships.
    local other
    for other in $(kubectl get sc \
        -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
        [[ "$other" == "$sc" ]] && continue
        echo "Demoting previous default StorageClass \"$other\""
        kubectl patch storageclass "$other" \
            -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'
    done
}

function destroy_tf_resources() {
    source tf.sh
    echo -e "Destroying resources on AWS cloud"
    terragrunt run --all destroy
}

# ═══ helm: namespaces + image-pull secret ═════════════════════════════════════
# Create the 3 namespaces (common-services, signals, aggregator) if missing.
function create_namespaces() {
    echo -e "\nCreating namespaces: $CS_NS $SIGNALS_NS $AGG_NS"
    for ns in "$CS_NS" "$SIGNALS_NS" "$AGG_NS"; do
        kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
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
    bash "$SCRIPT_DIR/rotate-ghcr-pull.sh" "${GHCR_PAT:-}" "$CS_NS" "$SIGNALS_NS" "$AGG_NS"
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
# opentofu-generated per-chart overlay (-f order = precedence). The overlay
# already holds values at root level, so it feeds helm directly — no slicing.

# Monitoring's PVCs name their class explicitly instead of inheriting the
# cluster default the way postgres/redis do. That is not a preference: these
# four were ALREADY deployed with the name written into their StatefulSet
# volumeClaimTemplates and Grafana's PVC, and both are immutable, so a render
# that omits it is rejected on every existing cluster.
#
# Set here rather than in the chart so the value stays platform-neutral, and
# one path at a time because kube-prometheus-stack and loki expose no global
# storage key. These four are the whole set: jaeger and otelcollector are
# disabled, and alloy is a DaemonSet (it has a PVC only in statefulset mode).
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
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $sc_args \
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
# apply_default_sc (the no-arg bootstrap), NOT here — run it by hand if PVCs come
# up Pending on a cluster that never had one.
function deploy_common_services() {
    apply_kong_crds
    echo -e "\nDeploying common-services"
    helm upgrade --install "$CS_REL" "$CS_DIR" \
        -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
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
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

function deploy_signals() {
    echo -e "\nDeploying signals"
    fetch_signals_configs
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" \
        -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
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
        -f "$GLOBAL_VALUES" \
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
        echo "    then re-run: bash install.sh restart_aggregator_config_consumers" >&2
    fi
    return 0
}

# Renders nothing unless _campaign_manager_enabled / its sync toggles are on.
function deploy_campaign_manager() {
    echo -e "\nDeploying campaign-manager"
    helm upgrade --install "$CM_REL" "$CM_DIR" \
        -n "$CM_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

function create_s3_exporter_image_pull_secret() {
    local pat="${S3E_GHCR_PAT:-}"
    if [[ -z "$pat" ]] && kubectl -n "$S3E_NS" get secret "$S3E_PULL_SECRET" >/dev/null 2>&1; then
        echo "Secret $S3E_PULL_SECRET exists in $S3E_NS; keeping it (set S3E_GHCR_PAT to replace)."
        return 0
    fi
    [[ -n "$pat" ]] || { read -rsp "GHCR PAT for the s3-export image (read:packages): " pat; echo; }
    [[ -n "$pat" ]] || { echo "ERROR: empty PAT" >&2; exit 1; }
    local user="${S3E_GHCR_USER:-}"
    [[ -n "$user" ]] || { echo "ERROR: set S3E_GHCR_USER to the GitHub account that owns S3E_GHCR_PAT" >&2; exit 1; }
    kubectl get ns "$S3E_NS" >/dev/null 2>&1 || kubectl create ns "$S3E_NS"
    kubectl create secret docker-registry "$S3E_PULL_SECRET" \
        --docker-server=ghcr.io --docker-username="$user" --docker-password="$pat" \
        -n "$S3E_NS" --dry-run=client -o yaml | kubectl apply -f -
}

function deploy_s3_exporter() {
    echo -e "\nDeploying s3-export"
    create_s3_exporter_image_pull_secret
    helm upgrade --install "$S3E_REL" "$S3E_DIR" \
        -n "$S3E_NS" --create-namespace \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        --set-json "s3-export.imagePullSecrets=[{\"name\":\"$S3E_PULL_SECRET\"}]" \
        $EXTRA_HELM_ARGS \
        --wait --timeout 5m
}

# ═══ helm: exchange layer ═════════════════════════════════════════════════════
# external-secrets → openbao → (CA + AppRole credentials) → exchange. Deployed only when
# _exchange_enabled is true in global-values.yaml; the same switch makes
# common-services' bootstrap Job create the registry's Postgres role + database,
# so deploy_common_services must have run with it on first.

# Reads the anchor itself: global-values.yaml is the only place the switch lives,
# and install.sh has no YAML parser.
function _exchange_enabled() {
    grep -Eq '^_exchange_enabled:[[:space:]]*&exchange_enabled[[:space:]]+true([[:space:]]|$)' "$GLOBAL_VALUES"
}

# External Secrets Operator + its CRDs. Before openbao: that release creates a
# ClusterSecretStore, a kind whose CRD this one installs.
function deploy_external_secrets() {
    echo -e "\nDeploying external-secrets"
    helm upgrade --install "$ESO_REL" "$ESO_DIR" \
        -n "$ESO_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
        $IMAGE_PULL_HELM_ARGS \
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
        echo "       with cluster access (bash install.sh deploy_openbao): a key generated on a" >&2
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
# is: once the operator login works there is nothing to do and the root token is
# not read. Initialised but no working login needs the root token, from BAO_TOKEN
# or $OPENBAO_INIT_OUT.
function configure_openbao() {
    local initialized="" i
    for i in $(seq 1 30); do
        initialized="$(_bao_status | jq -r .initialized 2>/dev/null || true)"
        [[ "$initialized" == true || "$initialized" == false ]] && break
        sleep 2
    done
    if [[ "$initialized" != true && "$initialized" != false ]]; then
        echo "ERROR: could not reach OpenBao in $BAO_NS/$OPENBAO_POD" >&2
        exit 1
    fi
    if [[ "$initialized" == true ]] &&
       "$OPENBAO_SCRIPTS/openbao-login.sh" --env "$environment" \
           --namespace "$BAO_NS" --pod "$OPENBAO_POD" >/dev/null 2>&1; then
        echo "✔ OpenBao is initialised and configured"
        return 0
    fi
    if [[ "$initialized" == false && "${GITHUB_ACTIONS:-}" == true ]]; then
        echo "ERROR: OpenBao is not initialised. Initialise it by hand from a machine with cluster" >&2
        echo "       access (bash install.sh deploy_openbao): on a CI runner the root token and" >&2
        echo "       recovery keys would be lost when the job ends." >&2
        exit 1
    fi
    if [[ "$initialized" == true && -z "${BAO_TOKEN:-}" && ! -f "$OPENBAO_INIT_OUT" ]]; then
        echo "ERROR: OpenBao is initialised but the operator login fails, and there is no root" >&2
        echo "       token to configure it with (no BAO_TOKEN, no $OPENBAO_INIT_OUT). With it:" >&2
        echo "         BAO_TOKEN=... bash install.sh configure_openbao" >&2
        exit 1
    fi
    echo -e "\nConfiguring OpenBao (scripts/openbao/openbao-configure.sh)"
    "$OPENBAO_SCRIPTS/openbao-configure.sh" --env "$environment" \
        --namespace "$BAO_NS" --pod "$OPENBAO_POD" \
        --eso-namespace "$ESO_NS" --init-out "$OPENBAO_INIT_OUT"
    if [[ "$initialized" == false ]]; then
        echo "⚠ the root token and recovery keys are in $OPENBAO_INIT_OUT -- move that file"
        echo "  into the password manager and delete it."
    fi
}

# OpenBao, its TLS certificate and the ClusterSecretStore. NO --wait: the pod is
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
        -f "$GLOBAL_VALUES" \
        $IMAGE_PULL_HELM_ARGS \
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
# the AppRole credentials the adapter and keygen log in with (Secrets
# exchange-adapter-vault and exchange-keygen-vault). Creating the credentials
# takes an admin token once -- BAO_TOKEN, or the root token in $OPENBAO_INIT_OUT;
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
    for s in exchange-adapter-vault exchange-keygen-vault; do
        [[ "$(kubectl -n "$EX_NS" get secret "$s" -o jsonpath='{.metadata.annotations.bluedots/exchange-id}' 2>/dev/null || true)" == "$id" ]] || ok=false
    done
    if [[ "$ok" == true ]]; then
        echo "✔ AppRole credentials for $id present"
        return 0
    fi
    if [[ -n "${BAO_TOKEN:-}" ]]; then
        root="$BAO_TOKEN"
    elif [[ -f "$OPENBAO_INIT_OUT" ]]; then
        root="$(jq -r '.root_token // empty' "$OPENBAO_INIT_OUT")"
    fi
    if [[ -z "$root" ]]; then
        echo "ERROR: the exchange's AppRole credentials for $id do not exist yet, and creating them" >&2
        echo "       takes OpenBao's root token, which is not here (no BAO_TOKEN, no $OPENBAO_INIT_OUT)." >&2
        if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
            echo "       Run it once by hand from a machine with cluster access:" >&2
        fi
        echo "         BAO_TOKEN=<root token> bash install.sh configure_exchange_vault" >&2
        exit 1
    fi
    BAO_TOKEN="$root" "$OPENBAO_SCRIPTS/openbao-exchange-approles.sh" --exchange-id "$id" \
        --namespace "$BAO_NS" --pod "$OPENBAO_POD" --exchange-namespace "$EX_NS"
}

# Registry, adapter, keygen hook Job and front door. The registry's database and
# role come from common-services' bootstrap Job.
function deploy_exchange() {
    echo -e "\nDeploying exchange"
    helm upgrade --install "$EX_REL" "$EX_DIR" \
        -n "$EX_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" \
        -f "$GLOBAL_IMAGES" \
        -f "$GLOBAL_VALUES" \
        -f "$GLOBAL_CLOUD_VALUES" \
        -f "$GLOBAL_SECRETS" \
        $IMAGE_PULL_HELM_ARGS \
        $EXTRA_HELM_ARGS \
        --wait --timeout 10m
}

# The whole layer, in order. Safe to re-run: every step checks before it acts.
function deploy_exchange_layer() {
    if ! _exchange_enabled; then
        echo "ERROR: _exchange_enabled is not true in $GLOBAL_VALUES. Set it together with the" >&2
        echo "       registry passwords in global-secrets.yaml, and run deploy_common_services first." >&2
        exit 1
    fi
    deploy_external_secrets
    deploy_openbao
    configure_exchange_vault
    deploy_exchange
}

# ═══ helm: deploy everything ══════════════════════════════════════════════════
# 3) Full stack, in dependency order: namespaces+secrets → common-services →
#    signals → aggregator → campaign-manager.
function deploy_all_services() {
    preflight
    create_namespaces_and_secrets
    deploy_monitoring
    deploy_common_services
    deploy_keycloak
    deploy_signals
    if _exchange_enabled; then
        deploy_exchange_layer
    fi
    deploy_aggregator
    deploy_campaign_manager
    fix_acme_issuer_uri
    echo -e "\n✔ all releases deployed: monitoring, common-services, keycloak, signals,$(_exchange_enabled && echo ' external-secrets, openbao, exchange,') aggregator, campaign-manager"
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
# ClusterSecretStore in the cluster. The Secrets they created stay.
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
# 5) Tear down all 4 in reverse dependency order.
function cleanup_all_services() {
    destroy_aggregator
    destroy_exchange
    destroy_openbao
    destroy_external_secrets
    destroy_signals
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
    for f in "$GLOBAL_SECRETS" "$GLOBAL_CLOUD_VALUES"; do
        test -f "$f" || {
            echo "ERROR: values file not found: $f" >&2
            echo "       Run \`terragrunt run --all apply\` from $SCRIPT_DIR first." >&2
            exit 1
        }
    done
    echo "context : $(kubectl config current-context)"
    echo "secrets : $GLOBAL_SECRETS"
    echo "cloud   : $GLOBAL_CLOUD_VALUES"
    echo "config  : $GLOBAL_VALUES (user-edited non-secret config)"
}

# helm lint all 6 charts.
function lint() {
    helm lint "$MON_DIR"
    helm lint "$CS_DIR"
    helm lint "$SIGNALS_DIR"
    # Keycloak guards its secrets the same way the aggregator does, AND requires a
    # realm name with no literal default (the realm is per-instance). Static
    # renders have neither, so supply both.
    helm lint "$KC_DIR" --set global.existingSecret=lint-only --set global.keycloakRealm=lint-only
    # Realm content invariants — no localhost redirects, no test users, org_owner
    # present, all 7 clients, gate scoped to the portal. See scripts/assert-realm.sh.
    bash "$REPO_ROOT/scripts/assert-realm.sh"
    # Shell invariants that `bash -n` cannot see — currently a commented-out flag
    # parked inside a `\`-continued command, which silently truncates that command's
    # arguments. Checks the shared scripts AND this env's own install.sh.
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
    helm lint "$ESO_DIR"
    helm lint "$BAO_DIR"
    # Same secret guard as the aggregator: no real registry password at lint time.
    helm lint "$EX_DIR" --set global.existingSecret=lint-only -f "$GLOBAL_IMAGES" \
        --set global.exchange.exchangeId=lint-only.invalid \
        --set exchange-frontdoor.toolbox.image.tag=lint-only
}

# helm --dry-run all 6 charts against the current cluster (renders + server-side checks,
# installs nothing). Runs preflight first.
function dry_run() {
    preflight
    fetch_signals_configs
    fetch_aggregator_configs
    local mon_sc_args
    mon_sc_args="$(_monitoring_sc_args)"
    helm upgrade --install "$MON_REL" "$MON_DIR" -n "$MON_NS" --create-namespace \
        -f "$GLOBAL_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $mon_sc_args --dry-run
    helm upgrade --install "$CS_REL" "$CS_DIR" -n "$CS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$KC_REL" "$KC_DIR" -n "$KC_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$AGG_REL" "$AGG_DIR" -n "$AGG_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    helm upgrade --install "$CM_REL" "$CM_DIR" -n "$CM_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    if _exchange_enabled; then
        helm upgrade --install "$ESO_REL" "$ESO_DIR" -n "$ESO_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
        # Server-side checks need the ClusterSecretStore CRD, i.e. external-secrets installed.
        helm upgrade --install "$BAO_REL" "$BAO_DIR" -n "$BAO_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
        helm upgrade --install "$EX_REL" "$EX_DIR" -n "$EX_NS" --create-namespace \
            -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
    fi
}

# helm --dry-run ONLY signals, with the same -f layering as deploy_signals.
# Installs nothing. Two reasons this exists next to `dry_run`:
#   - CI can only `helm lint` signals (its `helm template` needs the network
#     schemas fetch_signals_configs pulls at deploy time), so a full render of
#     this chart is never validated automatically — only here.
#   - `dry_run` walks all 6 charts and stops at the first failure, so an
#     unrelated break in monitoring/common-services hides signals entirely.
# Unlike `lint`, this loads the env values files, so it catches YAML anchor and
# values-layering breakage that lint cannot see.
function dry_run_signals() {
    preflight
    fetch_signals_configs
    helm upgrade --install "$SIGNALS_REL" "$SIGNALS_DIR" -n "$SIGNALS_NS" --create-namespace \
        -f "$GLOBAL_RESOURCES" -f "$GLOBAL_IMAGES" -f "$GLOBAL_VALUES" -f "$GLOBAL_CLOUD_VALUES" -f "$GLOBAL_SECRETS" $IMAGE_PULL_HELM_ARGS $EXTRA_HELM_ARGS --dry-run
}

# ─── dispatcher ──────────────────────────────────────────────────────────────
function invoke_functions() {
    for func in "$@"; do
        $func
    done
}

if [ $# -eq 0 ]; then
    echo -e "\nPlease ensure you have updated all the mandatory variables as mentioned in the documentation."
    echo "The installation will fail if any of the mandatory variables are missing."
    echo "Press Enter to continue..."
    read -r
    create_tf_backend
    # backup_configs
    create_tf_resources
    apply_default_sc
else
    invoke_functions "$@"
fi
