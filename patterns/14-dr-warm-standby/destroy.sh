#!/usr/bin/env bash
# Delete every stack of pattern 14 (DR: warm standby) in both Regions, in reverse order.
#
# Usage:
#   patterns/14-dr-warm-standby/destroy.sh <environment>
#
# Environment variables: PROJECT_NAME, PRIMARY_REGION, DR_REGION, AWS_PROFILE (same as deploy.sh)
#   EMPTY_BUCKETS=true   empty the canary artifacts bucket first (it blocks stack deletion otherwise)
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
#   * The replicated secrets are removed with the primary stack (replicas included).
#   * The canary artifacts bucket in the DR Region is emptied automatically only if EMPTY_BUCKETS=true.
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

if [[ "${EMPTY_BUCKETS:-false}" == "true" ]]; then
  bucket="$(aws cloudformation describe-stack-resources --region "$DR_REGION" \
    --stack-name "$(stack_name 40-dr-routing-automation)" \
    --query "StackResources[?LogicalResourceId=='CanaryArtifactsBucket'].PhysicalResourceId" --output text 2>/dev/null || true)"
  if [[ -n "$bucket" && "$bucket" != "None" ]]; then
    echo "--  Emptying s3://$bucket"
    aws s3 rm "s3://$bucket" --recursive --region "$DR_REGION" >/dev/null || true
  fi
fi

# DR Region first (reverse of deploy.sh), then the primary Region.
delete_stack "$DR_REGION" 40-dr-routing-automation
delete_stack "$DR_REGION" 30-dr-warm-standby
delete_stack "$DR_REGION" 20-dr-network
delete_stack "$PRIMARY_REGION" 10-primary-app
delete_stack "$PRIMARY_REGION" 00-primary-network

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted. Retained resources (prod) must be reviewed manually."
