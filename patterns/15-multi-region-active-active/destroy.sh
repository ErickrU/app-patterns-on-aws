#!/usr/bin/env bash
# Delete every stack of pattern 15 (multi-Region active-active) in both Regions, in reverse order.
#
# Usage:
#   patterns/15-multi-region-active-active/destroy.sh <environment>
#
# Environment variables: PROJECT_NAME, PRIMARY_REGION, SECONDARY_REGION (or DR_REGION), AWS_PROFILE
# (same defaults as deploy.sh: app-patterns, us-east-1, us-west-2).
#
# Notes:
#   * In prod the global table (DeletionPolicy Retain + deletion protection) and the KMS keys stay
#     behind on purpose. Disable deletion protection on BOTH replicas before deleting the table:
#       aws dynamodb update-table --region <region> --table-name <table> --no-deletion-protection-enabled
#   * The replicated secret is removed with the primary regional stack. If deletion is refused
#     because of the replica, remove the replica first:
#       aws secretsmanager remove-regions-from-replication --secret-id <name> --remove-replica-regions <secondary>
#   * The Parameter Store "mode" value is reset by redeploying, not by this script.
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
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
SECONDARY_REGION="${SECONDARY_REGION:-${DR_REGION:-us-west-2}}"

# delete_layer <region> <layer>
delete_layer() {
  local region="$1" layer="$2"
  local stack="${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-${layer}"
  if ! aws cloudformation describe-stacks --region "$region" --stack-name "$stack" >/dev/null 2>&1; then
    echo "--  [$region] $stack does not exist, skipping"
    return 0
  fi
  echo "==> [$region] Deleting $stack"
  aws cloudformation delete-stack --region "$region" --stack-name "$stack"
  aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$stack"
}

# Reverse of deploy.sh: observability (both), routing (primary), regional (secondary, then
# primary because the primary owns the replicated secret), global table (primary).
delete_layer "$SECONDARY_REGION" 30-observability
delete_layer "$PRIMARY_REGION" 30-observability
delete_layer "$PRIMARY_REGION" 20-routing
delete_layer "$SECONDARY_REGION" 10-regional-stack
delete_layer "$PRIMARY_REGION" 10-regional-stack
delete_layer "$PRIMARY_REGION" 00-global-table

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted in $PRIMARY_REGION and $SECONDARY_REGION."
echo "Retained resources (prod): KMS keys (pending deletion window) and the global table. Review them in the console."
