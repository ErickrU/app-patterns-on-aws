#!/usr/bin/env bash
# Delete every stack of pattern 13 (DR: pilot light) in both Regions, in reverse order.
#
# Usage:
#   patterns/13-dr-pilot-light/destroy.sh <environment>
#
# Environment variables: PROJECT_NAME, PRIMARY_REGION, DR_REGION, AWS_PROFILE (same as deploy.sh)
#
# Order matters: the DR secondary cluster must leave the global database before the primary
# cluster and the global cluster can be deleted, so the DR Region is destroyed first.
#
# Notes:
#   * prod keeps final snapshots and the KMS keys (30-day pending deletion) by design. Deletion
#     protection on the clusters, the global cluster and the ALBs must be switched off first:
#       aws rds modify-db-cluster --region <r> --db-cluster-identifier <id> --no-deletion-protection
#       aws rds modify-global-cluster --global-cluster-identifier <id> --no-deletion-protection
#   * If a failover left the DR cluster as the writer, run Mode=switchback first or delete manually.
#   * The replicated secret is removed with the primary stack (replica included).
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,19p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"
PATTERN_SHORT="${PATTERN_NAME#*-}"
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"

stack_name() { echo "${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-$1"; }

delete_stack() {
  local region="$1" layer="$2" stack
  stack="$(stack_name "$layer")"
  if ! aws cloudformation describe-stacks --region "$region" --stack-name "$stack" >/dev/null 2>&1; then
    echo "--  [$region] $stack does not exist, skipping"
    return 0
  fi
  echo "==> [$region] Deleting $stack"
  aws cloudformation delete-stack --region "$region" --stack-name "$stack"
  aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$stack"
}

echo "Pattern $PATTERN_NAME | project=$PROJECT_NAME env=$ENVIRONMENT primary=$PRIMARY_REGION dr=$DR_REGION"

# DR Region first (reverse of deploy.sh), then the primary Region.
delete_stack "$DR_REGION" 40-dr-failover-automation
delete_stack "$DR_REGION" 30-dr-pilot-light
delete_stack "$DR_REGION" 20-dr-network
delete_stack "$PRIMARY_REGION" 10-primary-app
delete_stack "$PRIMARY_REGION" 00-primary-network

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted. Retained resources (prod) must be reviewed manually."
