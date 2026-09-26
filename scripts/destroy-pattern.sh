#!/usr/bin/env bash
# Delete every CloudFormation layer of a pattern, in reverse lexical order.
#
# Usage:
#   scripts/destroy-pattern.sh <pattern-dir> <environment>
#
# Environment variables: PROJECT_NAME, AWS_REGION, AWS_PROFILE (same as deploy-pattern.sh)
#
# Notes:
#   * Resources with DeletionPolicy: Retain (prod buckets, snapshots, KMS keys) are left in place
#     on purpose. Review them in the console after the stacks are gone.
#   * S3 buckets that still contain objects block stack deletion. Empty them first:
#       aws s3 rm s3://<bucket> --recursive
set -euo pipefail

if [[ $# -lt 2 ]]; then
  sed -n '2,15p' "$0"
  exit 1
fi

PATTERN_DIR="${1%/}"
ENVIRONMENT="$2"
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
PATTERN_NAME="$(basename "$PATTERN_DIR")"
PATTERN_SHORT="${PATTERN_NAME#*-}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")

# Globs expand in lexical order; walk the array backwards to destroy in reverse deploy order.
templates=("$PATTERN_DIR"/cloudformation/*.yaml)
for ((i = ${#templates[@]} - 1; i >= 0; i--)); do
  template="${templates[$i]}"
  layer="$(basename "$template" .yaml)"
  stack_name="${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-${layer}"
  if ! aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$stack_name" >/dev/null 2>&1; then
    echo "--  $stack_name does not exist, skipping"
    continue
  fi
  echo "==> Deleting $stack_name"
  aws cloudformation delete-stack "${REGION_ARGS[@]}" --stack-name "$stack_name"
  aws cloudformation wait stack-delete-complete "${REGION_ARGS[@]}" --stack-name "$stack_name"
done

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted."
