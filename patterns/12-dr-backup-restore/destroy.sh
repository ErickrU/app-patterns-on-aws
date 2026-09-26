#!/usr/bin/env bash
# Delete every stack of pattern 12 (DR: backup and restore) in both Regions, in reverse order.
#
# Usage:
#   patterns/12-dr-backup-restore/destroy.sh <environment>
#
# Environment variables: PROJECT_NAME, PRIMARY_REGION, DR_REGION, AWS_PROFILE (same as deploy.sh)
#   EMPTY_BUCKETS=true            empty the data, replica and reports buckets first (dev clean-up)
#   DELETE_RECOVERY_POINTS=true   delete every recovery point in both vaults first. A vault that
#                                 still holds recovery points cannot be deleted. Irreversible.
#
# Notes:
#   * prod keeps vaults, buckets, the demo table and KMS keys (DeletionPolicy: Retain).
#   * A vault with Vault Lock in compliance mode cannot be emptied or deleted until every
#     recovery point has expired; the stack deletion will fail on that resource by design.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,15p' "$0"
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

stack_exists() {
  aws cloudformation describe-stacks --region "$1" --stack-name "$2" >/dev/null 2>&1
}

# empty_bucket <region> <bucket-name>: deletes all versions and delete markers (versioned buckets).
empty_bucket() {
  local region="$1" bucket="$2"
  [[ -z "$bucket" || "$bucket" == "None" ]] && return 0
  if ! aws s3api head-bucket --region "$region" --bucket "$bucket" >/dev/null 2>&1; then
    return 0
  fi
  echo "--  Emptying s3://$bucket ($region)"
  python3 - "$region" "$bucket" <<'PY'
import sys, boto3
region, bucket = sys.argv[1:]
s3 = boto3.client("s3", region_name=region)
paginator = s3.get_paginator("list_object_versions")
for page in paginator.paginate(Bucket=bucket):
    objs = [{"Key": o["Key"], "VersionId": o["VersionId"]}
            for k in ("Versions", "DeleteMarkers") for o in page.get(k, [])]
    for i in range(0, len(objs), 1000):
        s3.delete_objects(Bucket=bucket, Delete={"Objects": objs[i:i + 1000], "Quiet": True})
PY
}

# empty_vault <region> <vault-name>: deletes every recovery point (fails on locked vaults).
empty_vault() {
  local region="$1" vault="$2"
  [[ -z "$vault" || "$vault" == "None" ]] && return 0
  if ! aws backup describe-backup-vault --region "$region" --backup-vault-name "$vault" >/dev/null 2>&1; then
    return 0
  fi
  echo "--  Deleting recovery points in vault $vault ($region)"
  local arns
  arns="$(aws backup list-recovery-points-by-backup-vault --region "$region" --backup-vault-name "$vault" \
    --query 'RecoveryPoints[].RecoveryPointArn' --output text)"
  for arn in $arns; do
    [[ "$arn" == "None" ]] && continue
    aws backup delete-recovery-point --region "$region" --backup-vault-name "$vault" --recovery-point-arn "$arn" || true
  done
}

delete_stack() {
  local region="$1" layer="$2" stack
  stack="$(stack_name "$layer")"
  if ! stack_exists "$region" "$stack"; then
    echo "--  [$region] $stack does not exist, skipping"
    return 0
  fi
  echo "==> [$region] Deleting $stack"
  aws cloudformation delete-stack --region "$region" --stack-name "$stack"
  aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$stack"
}

stack_output() {
  aws cloudformation describe-stacks --region "$1" --stack-name "$(stack_name "$2")" \
    --query "Stacks[0].Outputs[?OutputKey=='$3'].OutputValue" --output text 2>/dev/null || true
}

echo "Pattern $PATTERN_NAME | project=$PROJECT_NAME env=$ENVIRONMENT primary=$PRIMARY_REGION dr=$DR_REGION"

if [[ "${EMPTY_BUCKETS:-false}" == "true" ]]; then
  empty_bucket "$PRIMARY_REGION" "$(stack_output "$PRIMARY_REGION" 20-primary-region-s3-replication DataBucketName)"
  empty_bucket "$PRIMARY_REGION" "$(stack_output "$PRIMARY_REGION" 10-primary-region-backup ReportsBucketName)"
  empty_bucket "$DR_REGION" "$(stack_output "$DR_REGION" 05-dr-region-s3-destination ReplicaBucketName)"
fi
if [[ "${DELETE_RECOVERY_POINTS:-false}" == "true" ]]; then
  empty_vault "$PRIMARY_REGION" "$(stack_output "$PRIMARY_REGION" 10-primary-region-backup BackupVaultName)"
  empty_vault "$DR_REGION" "$(stack_output "$DR_REGION" 00-dr-region-vault DrBackupVaultName)"
fi

# Reverse of deploy.sh: primary Region first (it references the DR outputs), then DR Region.
delete_stack "$PRIMARY_REGION" 30-primary-region-observability
delete_stack "$PRIMARY_REGION" 20-primary-region-s3-replication
delete_stack "$PRIMARY_REGION" 10-primary-region-backup
delete_stack "$DR_REGION" 05-dr-region-s3-destination
delete_stack "$DR_REGION" 00-dr-region-vault

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deleted. Retained resources (prod) must be reviewed manually."
