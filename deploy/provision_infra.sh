#!/bin/bash
# Creates the cloud infra for one instance. Needs INSTANCE_DIR (the instance folder): export INSTANCE_DIR=deploy/<instance>; deploy/provision_infra.sh <cloud> [...]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -n "${INSTANCE_DIR:-}" ]] || { echo "ERROR: INSTANCE_DIR is not set; export INSTANCE_DIR=deploy/<instance>" >&2; exit 1; }
[[ -d "$INSTANCE_DIR" ]] || { echo "ERROR: INSTANCE_DIR=$INSTANCE_DIR is not a folder" >&2; exit 1; }
INSTANCE_DIR="$(cd "$INSTANCE_DIR" && pwd)"
for f in global-values.yaml infra.yaml; do
    [[ -f "$INSTANCE_DIR/$f" ]] || { echo "ERROR: no $f in $INSTANCE_DIR; INSTANCE_DIR must be an instance folder" >&2; exit 1; }
done
[[ "$INSTANCE_DIR" != "$REPO_ROOT/deploy/template" ]] || { echo "ERROR: deploy/template is the starting copy, not an instance; copy it to deploy/<instance>" >&2; exit 1; }
export INSTANCE_DIR

# Scalar at a dotted path (block mappings only), quotes and comment stripped; empty when absent.
_yaml_get() {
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

# Default StorageClass from infra.yaml cluster.storage_class (gp3 when absent).
STORAGE_CLASS_TYPE=$(_yaml_get "$INSTANCE_DIR/infra.yaml" cluster.storage_class)
STORAGE_CLASS_TYPE="${STORAGE_CLASS_TYPE:-gp3}"

# The RDS password comes from secrets.yaml; only needed when infra.yaml database.enabled is not false.
need_secrets() {
    [[ "$(_yaml_get "$INSTANCE_DIR/infra.yaml" database.enabled)" != "false" ]] || return 0
    [[ -f "$INSTANCE_DIR/secrets.yaml" ]] || { echo "ERROR: no secrets.yaml in $INSTANCE_DIR (the database password comes from it); run deploy/generate_secrets.sh first" >&2; exit 1; }
}

usage() {
    cat >&2 <<EOF
Usage: INSTANCE_DIR=deploy/<instance> deploy/provision_infra.sh <cloud> [action]
  <cloud>                         full setup: state backend (if missing), all pieces, default StorageClass
  <cloud> plan|destroy            plan or destroy all pieces
  <cloud> plan-destroy            show what destroy would remove (changes nothing)
  <cloud> <piece> [plan|apply|destroy|plan-destroy]   one piece (default: apply)
  <cloud> backend|default_sc      only the state backend, or only the default StorageClass
  aws shared_vpc [plan|apply|destroy|plan-destroy]   the shared VPC instance: network, then the VPN host unless vpn.enabled is false
  aws grant_admin [<principal-arn>|--list|--dry-run]   give an IAM principal (default: you) cluster-admin on the EKS cluster
Clouds: aws. Pieces (aws): $(aws_pieces | tr '\n' ' ')(also cluster=eks, database=rds, vpn=pritunl)
Set AUTO_APPROVE=1 to skip apply/destroy prompts on a single piece.
EOF
    exit 2
}

aws_units() { echo "$REPO_ROOT/infra/aws/units"; }
aws_pieces() { find "$(aws_units)" -mindepth 2 -maxdepth 2 -name terragrunt.hcl | xargs -n1 dirname | xargs -n1 basename | sort; }

# True when $1 is set to something other than 0/false/no.
_truthy() { local v; v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]'); [[ -n "$v" && ! "$v" =~ ^(0|false|no|n)$ ]]; }

# Stops when the kube context is not this instance's cluster; ALLOW_CONTEXT_MISMATCH=1 skips it.
_check_context() {
    local want cur clu
    want="$(_yaml_get "$INSTANCE_DIR/infra.yaml" name)-$(_yaml_get "$INSTANCE_DIR/infra.yaml" environment)-cluster"
    cur="$(kubectl config current-context 2>/dev/null || true)"
    clu="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null || true)"
    [[ "$cur $clu" == *"$want"* ]] && return 0
    _truthy "${ALLOW_CONTEXT_MISMATCH:-}" && return 0
    echo "ERROR: kube context '$cur' is not this instance's cluster ($want). Run: aws eks update-kubeconfig --name $want --region <region>, or set ALLOW_CONTEXT_MISMATCH=1." >&2
    return 1
}

aws_backend() {
    echo "Creating the state backend"
    ( cd "$INSTANCE_DIR" && bash "$REPO_ROOT/infra/aws/scripts/create_tf_backend.sh" )
}

aws_env() {
    [[ -f "$INSTANCE_DIR/tf.sh" ]] || aws_backend
    # shellcheck disable=SC1091
    source "$INSTANCE_DIR/tf.sh"
}

# Deletes the cluster's LoadBalancer Services (Kubernetes-made ELBs tofu does not track) so network destroy is not blocked.
aws_clear_load_balancers() {
    local cluster region kc svcs svc err
    cluster="$(_yaml_get "$INSTANCE_DIR/infra.yaml" name)-$(_yaml_get "$INSTANCE_DIR/infra.yaml" environment)-cluster"
    region="$(_yaml_get "$INSTANCE_DIR/infra.yaml" region)"
    if ! err=$(aws eks describe-cluster --name "$cluster" --region "$region" 2>&1 >/dev/null); then
        [[ "$err" == *ResourceNotFoundException* ]] || { echo "ERROR: cannot check cluster $cluster in $region: $err" >&2; return 1; }
        echo "Cluster $cluster not found in $region; skipping LoadBalancer cleanup"; return 0
    fi
    kc="$(mktemp)"
    aws eks update-kubeconfig --name "$cluster" --region "$region" --kubeconfig "$kc" >/dev/null
    if ! svcs="$(kubectl --kubeconfig "$kc" get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"; then
        rm -f "$kc"; echo "ERROR: cluster $cluster is unreachable (private endpoint? connect the VPN); its load balancers would block the network destroy" >&2; return 1
    fi
    if [[ -n "$svcs" ]]; then
        echo "Cluster $cluster: destroy first deletes these LoadBalancer Services (their public endpoints go offline):"; echo "$svcs"
        if ! _truthy "${AUTO_APPROVE:-}"; then
            read -r -p "Continue? [y/N] " ans; [[ "$ans" =~ ^[Yy]$ ]] || { rm -f "$kc"; echo "Aborted"; return 1; }
        fi
        for svc in $svcs; do
            kubectl --kubeconfig "$kc" delete svc -n "${svc%%/*}" "${svc#*/}" --wait --timeout=300s
        done
    fi
    rm -f "$kc"
}

aws_all() {
    aws_env
    cd "$(aws_units)"
    case "$1" in
        plan)    terragrunt run --all init && terragrunt run --all plan ;;
        plan-destroy) terragrunt run --all init && terragrunt run --all -- plan -destroy ;;
        apply)   terragrunt run --all apply ;;
        destroy) aws_clear_load_balancers && terragrunt run --all destroy ;;
    esac
}

aws_piece() {
    local piece="$1" action="$2"
    case "$piece" in cluster) piece=eks ;; database) piece=rds ;; vpn) piece=pritunl ;; esac
    [[ -f "$(aws_units)/$piece/terragrunt.hcl" ]] || { echo "ERROR: unknown aws piece '$piece'" >&2; usage; }
    [[ "$action" =~ ^(plan|apply|destroy|plan-destroy)$ ]] || usage
    aws_env
    cd "$(aws_units)/$piece"
    echo "Running $action on $piece"
    case "$action" in
        plan)    terragrunt init && terragrunt plan ;;
        plan-destroy) terragrunt init && terragrunt plan -destroy ;;
        apply)   terragrunt init -input=false && terragrunt apply -input=false $(_truthy "${AUTO_APPROVE:-}" && echo -auto-approve) ;;
        destroy) { [[ "$piece" != eks ]] || aws_clear_load_balancers; } && terragrunt init -input=false && terragrunt destroy -input=false $(_truthy "${AUTO_APPROVE:-}" && echo -auto-approve) ;;
    esac
}

# Refuses when the shared VPC holds subnets this instance did not create (joined clusters); destroying would cut their NAT first.
aws_shared_vpc_check_empty() {
    local name env region vpc foreign
    name="$(_yaml_get "$INSTANCE_DIR/infra.yaml" name)"; env="$(_yaml_get "$INSTANCE_DIR/infra.yaml" environment)"
    region="$(_yaml_get "$INSTANCE_DIR/infra.yaml" region)"
    vpc="$(aws ec2 describe-vpcs --region "$region" --filters "Name=tag:Name,Values=$name-$env-vpc" --query 'Vpcs[0].VpcId' --output text)" || return 1
    [[ -n "$vpc" && "$vpc" != None ]] || return 0
    foreign="$(aws ec2 describe-subnets --region "$region" --filters "Name=vpc-id,Values=$vpc" \
        --query "Subnets[].[SubnetId, Tags[?Key=='BuildingBlock']|[0].Value]" --output text | awk -v n="$name" '$2 != n {print $1}')" || return 1
    [[ -z "$foreign" ]] || { echo "ERROR: VPC $vpc still has subnets from other clusters; destroy those clusters first:" >&2; echo "$foreign" >&2; return 1; }
}

# Shared VPC instance: network, then pritunl (reverse on destroy); pritunl is skipped when vpn.enabled is false.
aws_shared_vpc() {
    local action="${1:-apply}" vpn=true
    [[ "$(_yaml_get "$INSTANCE_DIR/infra.yaml" vpn.enabled)" != "false" ]] || vpn=false
    [[ "$action" =~ ^(plan|apply|destroy|plan-destroy)$ ]] || usage
    if [[ "$action" == destroy || "$action" == plan-destroy ]]; then
        aws_env
        aws_shared_vpc_check_empty
        [[ "$vpn" == false ]] || aws_piece pritunl "$action"
        aws_piece network "$action"
    else
        aws_piece network "$action"
        [[ "$vpn" == false ]] || aws_piece pritunl "$action"
    fi
}

# Makes $STORAGE_CLASS_TYPE the cluster default; creates it only when it is gp3, the one class defined here.
aws_default_sc() {
    local sc="$STORAGE_CLASS_TYPE" other
    _check_context || return 1
    echo "Default StorageClass $sc on kube context: $(kubectl config current-context)"
    if kubectl get sc "$sc" >/dev/null 2>&1; then
        echo "StorageClass \"$sc\" already exists -- marking it default"
    elif [[ "$sc" == "gp3" ]]; then
        kubectl apply -f "$REPO_ROOT/infra/aws/scripts/gp3-sc.yaml"
    else
        echo "ERROR: StorageClass \"$sc\" does not exist; create it on this platform first (only gp3 can be created here)." >&2
        return 1
    fi
    kubectl patch storageclass "$sc" -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
    for other in $(kubectl get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
        [[ "$other" == "$sc" ]] && continue
        echo "Demoting previous default StorageClass \"$other\""
        kubectl patch storageclass "$other" -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'
    done
}

[[ $# -ge 1 ]] || usage
cloud="$1"; shift
case "$cloud" in
    aws) ;;
    azure|gcp) echo "ERROR: no infra code for $cloud yet" >&2; exit 1 ;;
    *) usage ;;
esac

case "${1:-}" in
    backend|default_sc|grant_admin|shared_vpc|-h|--help) ;;
    *) need_secrets ;;
esac
case "${1:-}" in
    "")          aws_env; aws_all apply; aws_default_sc ;;
    plan|destroy|plan-destroy) aws_all "$1" ;;
    apply)       aws_all apply ;;
    backend)     aws_backend ;;
    default_sc)  aws_default_sc ;;
    shared_vpc)  aws_shared_vpc "${2:-apply}" ;;
    grant_admin) shift; bash "$REPO_ROOT/infra/aws/scripts/grant-cluster-admin.sh" "$@" ;;
    -h|--help)   usage ;;
    *)           aws_piece "$1" "${2:-apply}" ;;
esac
