# Shared environment resolution for the AWS Backup scripts in this directory.
# Sourced by every script here -- not meant to be run directly.
#
# Reads the instance's infra.yaml (deploy/<instance>, the cwd) and derives the
# vault/role/cluster names using the exact same convention modules/backup and modules/eks
# use, so these scripts need zero per-environment editing after the template is copied.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_DIR="$(cd "${INSTANCE_DIR:-$PWD}" && pwd)"  # the instance folder; run from deploy/<instance>
INFRA_VALUES="$ENV_DIR/infra.yaml"

if [ ! -f "$INFRA_VALUES" ]; then
  echo "Error: $INFRA_VALUES not found. Run this from deploy/<instance>, or set INSTANCE_DIR." >&2
  exit 1
fi

_infra_value() {  # top-level scalar from infra.yaml, quotes and trailing comment stripped
  sed -nE "s/^$1:[[:space:]]*\"?([^\"#]*[^\"#[:space:]])\"?.*/\1/p" "$INFRA_VALUES" | head -1
}

BUILDING_BLOCK="$(_infra_value name)"
ENVIRONMENT="$(_infra_value environment)"
REGION="$(_infra_value region)"

if [ -z "$BUILDING_BLOCK" ] || [ -z "$ENVIRONMENT" ] || [ -z "$REGION" ]; then
  echo "Error: couldn't read name / environment / region from $INFRA_VALUES" >&2
  exit 1
fi

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

# Same naming convention as modules/backup/main.tf (local.name) and modules/eks/main.tf
# (local.cluster_name) -- if either of those ever changes, update here too.
ENV_NAME="${BUILDING_BLOCK}-${ENVIRONMENT}"
VAULT_NAME="${ENV_NAME}-eks-backup-vault"
BACKUP_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ENV_NAME}-eks-backup-role"
RESTORE_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ENV_NAME}-eks-backup-restore-role"
CLUSTER_NAME="${ENV_NAME}-cluster"
CLUSTER_ARN="arn:aws:eks:${REGION}:${ACCOUNT_ID}:cluster/${CLUSTER_NAME}"

# The configured backup.retention_days, if this environment has set one (infra.yaml asserts no
# default for this on purpose -- see docs/eks-backup-plan or infra/CLAUDE.md). Empty if
# absent; scripts that use this should fall back sensibly rather than assume a number.
BACKUP_RETENTION_DAYS="$(grep -E '^[[:space:]]+retention_days:' "$INFRA_VALUES" | sed -E 's/^[[:space:]]*retention_days:[[:space:]]*([0-9]+).*/\1/' | head -1)"
