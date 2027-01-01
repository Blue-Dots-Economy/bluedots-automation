#!/bin/bash
# Creates the OpenTofu state storage for one Azure instance and writes $INSTANCE_DIR/tf.sh. Idempotent.
set -euo pipefail

if [[ -z "${INSTANCE_DIR:-}" || ! -f "$INSTANCE_DIR/infra.yaml" ]]; then
  echo "Error: set INSTANCE_DIR to an instance folder that has infra.yaml." >&2
  exit 1
fi
cd "$INSTANCE_DIR"

for t in yq az; do
  command -v "$t" >/dev/null || { echo "Error: $t is not installed." >&2; exit 1; }
done
az account show >/dev/null 2>&1 || { echo "Error: not logged in to Azure; run: az login" >&2; exit 1; }

building_block=$(yq -r '.name // ""' infra.yaml)
environment_name=$(yq -r '.environment // ""' infra.yaml)
location=$(yq -r '.region // ""' infra.yaml)
subscription=$(yq -r '.azure.subscription_id // ""' infra.yaml)

if [[ -z "$building_block" || -z "$environment_name" || -z "$location" || -z "$subscription" ]]; then
  echo "Error: name, environment, region and azure.subscription_id must be set in infra.yaml" >&2
  exit 1
fi
if ! [[ "$environment_name" =~ ^[a-z0-9]{1,9}$ ]]; then
  echo "Error: environment must be 1-9 lowercase alphanumeric characters" >&2
  exit 1
fi
az account set --subscription "$subscription"

# Own resource group, so destroying the instance never touches its state.
RG="${building_block}-${environment_name}-tfstate-rg"
alnum=$(printf '%s%s' "$building_block" "$environment_name" | tr -cd 'a-z0-9' | cut -c1-12)
ACCOUNT="${alnum}tf$(printf '%s' "$subscription/$RG" | sha1sum | cut -c1-6)"  # global name, 3-24 chars

echo "======================================"
echo "Azure OpenTofu Backend Setup"
echo "Subscription:    $subscription"
echo "Location:        $location"
echo "Resource group:  $RG"
echo "Storage account: $ACCOUNT (container tfstate)"
echo "======================================"

tags=(Environment="$environment_name" BuildingBlock="$building_block" ManagedBy=OpenTofu Purpose=OpenTofuState)

az group create --name "$RG" --location "$location" --tags "${tags[@]}" --output none

if az storage account show --name "$ACCOUNT" --resource-group "$RG" >/dev/null 2>&1; then
  echo "✓ Storage account $ACCOUNT already exists"
else
  az storage account create --name "$ACCOUNT" --resource-group "$RG" --location "$location" \
    --sku Standard_ZRS --kind StorageV2 --min-tls-version TLS1_2 --https-only true \
    --allow-blob-public-access false --allow-shared-key-access false --tags "${tags[@]}" --output none 2>/dev/null \
  || az storage account create --name "$ACCOUNT" --resource-group "$RG" --location "$location" \
    --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 --https-only true \
    --allow-blob-public-access false --allow-shared-key-access false --tags "${tags[@]}" --output none  # regions without zones
  az storage account blob-service-properties update --account-name "$ACCOUNT" --resource-group "$RG" \
    --enable-versioning true --enable-delete-retention true --delete-retention-days 30 --output none
  echo "✓ Storage account $ACCOUNT created"
fi

# State is read with Entra ID auth (shared keys are off), so the caller needs a data-plane role.
scope=$(az storage account show --name "$ACCOUNT" --resource-group "$RG" --query id -o tsv)
me=$(az ad signed-in-user show --query id -o tsv 2>/dev/null || az account show --query user.name -o tsv)
if [[ -z "$(az role assignment list --assignee "$me" --scope "$scope" --role "Storage Blob Data Contributor" --query '[0].id' -o tsv)" ]]; then
  az role assignment create --assignee "$me" --scope "$scope" --role "Storage Blob Data Contributor" --output none
  echo "Granted Storage Blob Data Contributor on $ACCOUNT; role assignments can take a few minutes to apply."
fi

for i in $(seq 1 12); do  # wait for the role to reach the data plane
  az storage container create --name tfstate --account-name "$ACCOUNT" --auth-mode login --output none 2>/dev/null && break
  [[ $i -eq 12 ]] && { echo "Error: cannot create container tfstate in $ACCOUNT (role not applied yet?); re-run later." >&2; exit 1; }
  sleep 10
done

cat > tf.sh <<EOF
export ARM_SUBSCRIPTION_ID=$subscription
export TF_BACKEND_RESOURCE_GROUP=$RG
export TF_BACKEND_STORAGE_ACCOUNT=$ACCOUNT
EOF

echo "✓ OpenTofu backend ready; next: deploy/provision_infra.sh azure (INSTANCE_DIR set to this folder)"
