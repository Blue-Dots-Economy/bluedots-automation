#!/bin/bash
# Gives an Entra ID principal (default: you) cluster-admin on the instance's AKS cluster via Azure RBAC.
# Usage: grant-cluster-admin.sh [<principal-object-id>|--list|--dry-run]
set -euo pipefail

[[ -n "${INSTANCE_DIR:-}" && -f "$INSTANCE_DIR/infra.yaml" ]] || { echo "Error: set INSTANCE_DIR to an instance folder that has infra.yaml." >&2; exit 1; }
command -v yq >/dev/null && command -v az >/dev/null || { echo "Error: yq and az are required." >&2; exit 1; }

infra="$INSTANCE_DIR/infra.yaml"
name=$(yq -r '.name' "$infra"); env=$(yq -r '.environment' "$infra")
subscription=$(yq -r '.azure.subscription_id // ""' "$infra")
rg=$(yq -r '.azure.resource_group // ""' "$infra"); rg="${rg:-$name-$env-rg}"
cluster="${CLUSTER_NAME:-$name-$env-cluster}"
roles=("Azure Kubernetes Service Cluster User Role" "Azure Kubernetes Service RBAC Cluster Admin")

[[ -n "$subscription" ]] && az account set --subscription "$subscription"
mode=grant; principal=""
case "${1:-}" in
  --list) mode=list ;;
  --dry-run) mode=dry ;;
  "") ;;
  *) principal="$1" ;;
esac

scope=$(az aks show -g "$rg" -n "$cluster" --query id -o tsv 2>/dev/null || true)
if [[ -z "$scope" ]]; then
  [[ "$mode" == dry ]] || { echo "Error: cluster $cluster not found in $rg." >&2; exit 1; }
  scope="/subscriptions/$subscription/resourceGroups/$rg/providers/Microsoft.ContainerService/managedClusters/$cluster"
fi

if [[ "$mode" == list ]]; then
  az role assignment list --scope "$scope" --query "[].{principal:principalName,type:principalType,role:roleDefinitionName}" -o table
  exit 0
fi

principal="${principal:-$(az ad signed-in-user show --query id -o tsv)}"
for role in "${roles[@]}"; do
  if [[ "$mode" == dry ]]; then
    echo "would assign \"$role\" to $principal on $scope"
  elif [[ -n "$(az role assignment list --assignee "$principal" --scope "$scope" --role "$role" --query '[0].id' -o tsv)" ]]; then
    echo "✓ \"$role\" already assigned to $principal"
  else
    az role assignment create --assignee "$principal" --scope "$scope" --role "$role" --output none
    echo "✓ assigned \"$role\" to $principal"
  fi
done
[[ "$mode" == dry ]] || echo "Then: az aks get-credentials -g $rg -n $cluster [--public-fqdn for a private cluster] && kubelogin convert-kubeconfig -l azurecli"
