#!/usr/bin/env bash
# Delete every stack of pattern 16 (cell-based architecture) in reverse order:
# observability, router, every cell (discovered by stack name prefix), control plane.
#
# Usage:
#   patterns/16-cell-based-architecture/destroy.sh <environment>
#
# Environment variables: PROJECT_NAME, AWS_REGION, AWS_PROFILE (same as deploy.sh)
#   FORCE_DELETE=true   deregister cells that still have tenants assigned. Without it, a cell stack
#                       whose tenants were never migrated fails to delete (the registry custom
#                       resource refuses, on purpose). The flag updates each cell stack with
#                       ForceDelete=true before deleting it.
#
# Notes:
#   * In prod the tables (mapping table and every cell table) have DeletionPolicy Retain and deletion
#     protection; the KMS keys wait out their pending-deletion window. Review them in the console.
#   * Empty tenant data you want to keep must be exported before this runs; cell tables in dev are deleted.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,17p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"
PATTERN_SHORT="${PATTERN_NAME#*-}"
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")
BASE="${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}"

delete_stack() {
  local stack="$1"
  if ! aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$stack" >/dev/null 2>&1; then
    echo "--  $stack does not exist, skipping"
    return 0
  fi
  echo "==> Deleting $stack"
  aws cloudformation delete-stack "${REGION_ARGS[@]}" --stack-name "$stack"
  aws cloudformation wait stack-delete-complete "${REGION_ARGS[@]}" --stack-name "$stack"
}

# force_deregister <cell-stack>: flip ForceDelete to true, keeping every other parameter.
force_deregister() {
  local stack="$1"
  echo "==> Setting ForceDelete=true on $stack"
  aws cloudformation update-stack "${REGION_ARGS[@]}" --stack-name "$stack" --use-previous-template \
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --parameters \
      ParameterKey=ForceDelete,ParameterValue=true \
      ParameterKey=ProjectName,UsePreviousValue=true \
      ParameterKey=Environment,UsePreviousValue=true \
      ParameterKey=CellId,UsePreviousValue=true \
      ParameterKey=MaxTenantsPerCell,UsePreviousValue=true \
      ParameterKey=CellRateLimit,UsePreviousValue=true \
      ParameterKey=CellBurstLimit,UsePreviousValue=true \
      ParameterKey=CodeRevision,UsePreviousValue=true \
      ParameterKey=StageName,UsePreviousValue=true >/dev/null
  aws cloudformation wait stack-update-complete "${REGION_ARGS[@]}" --stack-name "$stack"
}

delete_stack "$BASE-30-observability"
delete_stack "$BASE-20-router"

# Cells: whatever exists with the cell stack prefix, newest id first.
CELL_STACKS="$(aws cloudformation list-stacks "${REGION_ARGS[@]}" \
  --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE UPDATE_ROLLBACK_COMPLETE ROLLBACK_COMPLETE CREATE_FAILED DELETE_FAILED \
  --query "StackSummaries[?starts_with(StackName, '${BASE}-10-cell-')].StackName" --output text | tr '\t' '\n' | sort -r)"
for stack in $CELL_STACKS; do
  if [[ "${FORCE_DELETE:-false}" == "true" ]]; then
    force_deregister "$stack"
  fi
  delete_stack "$stack"
done

delete_stack "$BASE-00-control-plane"

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted."
