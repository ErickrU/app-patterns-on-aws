#!/usr/bin/env bash
# Deploy pattern 12 (DR: backup and restore) into two Regions, in dependency order.
#
# Usage:
#   patterns/12-dr-backup-restore/deploy.sh <environment> [Key=Value ...]
#
# Examples:
#   patterns/12-dr-backup-restore/deploy.sh dev
#   PRIMARY_REGION=eu-west-1 DR_REGION=eu-central-1 patterns/12-dr-backup-restore/deploy.sh prod
#   ONLY=10-primary-region-backup patterns/12-dr-backup-restore/deploy.sh dev VaultLockMode=governance
#
# Environment variables:
#   PROJECT_NAME     prefix for stack names and exports (default: app-patterns)
#   PRIMARY_REGION   Region that runs the workload and takes the backups (default: us-east-1)
#   DR_REGION        Region that receives the copies (default: us-west-2)
#   AWS_PROFILE      profile to use (default: from AWS CLI configuration)
#   ONLY=<layer>     deploy a single layer, e.g. ONLY=20-primary-region-s3-replication
#
# Layer -> Region mapping (file names carry the Region so the order is obvious):
#   00-dr-region-vault                 DR_REGION       vault, KMS key, notifications
#   05-dr-region-s3-destination        DR_REGION       replica bucket
#   10-primary-region-backup           PRIMARY_REGION  vault, plan, selections, audit, restore testing
#   20-primary-region-s3-replication   PRIMARY_REGION  data bucket + CRR, demo table
#   30-primary-region-observability    PRIMARY_REGION  alarms, EventBridge rules, dashboard
#
# Cross-Region wiring: outputs of the DR stacks are read with describe-stacks and passed as
# parameters to the primary stacks (DrVaultArn, DestinationBucketArn, DestinationKmsKeyArn,
# ReplicaBucketName). Parameter files under parameters/<env>/<layer>.json and Key=Value
# arguments are merged exactly like scripts/deploy-pattern.sh does.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,29p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
shift
EXTRA_PARAMS=("$@")

PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"          # 12-dr-backup-restore
PATTERN_SHORT="${PATTERN_NAME#*-}"                  # dr-backup-restore
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"

if [[ "$PRIMARY_REGION" == "$DR_REGION" ]]; then
  echo "PRIMARY_REGION and DR_REGION must differ (got $PRIMARY_REGION for both)" >&2
  exit 1
fi

stack_name() { echo "${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-$1"; }

# Merge base params + optional per-layer file + layer-specific args + CLI overrides into a
# temp JSON file, keeping only keys the template declares (same logic as the generic script).
build_params() {
  local layer_file="$1" param_file="$2" out="$3"
  shift 3
  python3 - "$layer_file" "$param_file" "$out" "$PROJECT_NAME" "$ENVIRONMENT" "$@" <<'PY'
import json, os, re, sys
layer, pfile, out, project, env, *extra = sys.argv[1:]
params = {"ProjectName": project, "Environment": env}
if os.path.exists(pfile):
    for item in json.load(open(pfile)):
        params[item["ParameterKey"]] = item["ParameterValue"]
for kv in extra:
    k, _, v = kv.partition("=")
    params[k] = v
declared = set()
text = open(layer).read()
m = re.search(r"^Parameters:\n(.*?)(?=^\S)", text, re.S | re.M)
if m:
    declared = set(re.findall(r"^  ([A-Za-z0-9]+):", m.group(1), re.M))
if declared:
    params = {k: v for k, v in params.items() if k in declared}
json.dump([{"ParameterKey": k, "ParameterValue": v} for k, v in params.items()], open(out, "w"))
PY
}

# deploy_stack <region> <layer> [Key=Value ...]
deploy_stack() {
  local region="$1" layer="$2"
  shift 2
  local template="$PATTERN_DIR/cloudformation/$layer.yaml"
  local stack param_file tmp_params
  stack="$(stack_name "$layer")"
  if [[ -n "${ONLY:-}" && "$layer" != "$ONLY" ]]; then
    return 0
  fi
  param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.json"
  tmp_params="$(mktemp)"
  # ${arr[@]+"${arr[@]}"} expands to nothing for an empty array without tripping set -u on bash 3.x.
  build_params "$template" "$param_file" "$tmp_params" "$@" ${EXTRA_PARAMS[@]+"${EXTRA_PARAMS[@]}"}

  echo "==> [$region] Deploying $stack from $(basename "$template")"
  aws cloudformation deploy --region "$region" \
    --stack-name "$stack" \
    --template-file "$template" \
    --parameter-overrides "file://$tmp_params" \
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --tags Project="$PROJECT_NAME" Environment="$ENVIRONMENT" Pattern="$PATTERN_NAME" ManagedBy=cloudformation \
    --no-fail-on-empty-changeset
  rm -f "$tmp_params"

  echo "    Outputs:"
  aws cloudformation describe-stacks --region "$region" --stack-name "$stack" \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table || true
}

# stack_output <region> <layer> <OutputKey>  -> prints the value (empty if the stack is missing)
stack_output() {
  local region="$1" layer="$2" key="$3"
  aws cloudformation describe-stacks --region "$region" --stack-name "$(stack_name "$layer")" \
    --query "Stacks[0].Outputs[?OutputKey=='${key}'].OutputValue" --output text 2>/dev/null || true
}

echo "Pattern $PATTERN_NAME | project=$PROJECT_NAME env=$ENVIRONMENT primary=$PRIMARY_REGION dr=$DR_REGION"

# --- DR Region first: the primary stacks need the vault and bucket ARNs -------------------
deploy_stack "$DR_REGION" 00-dr-region-vault
deploy_stack "$DR_REGION" 05-dr-region-s3-destination

DR_VAULT_ARN="$(stack_output "$DR_REGION" 00-dr-region-vault DrBackupVaultArn)"
DR_KMS_KEY_ARN="$(stack_output "$DR_REGION" 00-dr-region-vault DrKmsKeyArn)"
REPLICA_BUCKET_ARN="$(stack_output "$DR_REGION" 05-dr-region-s3-destination ReplicaBucketArn)"
REPLICA_BUCKET_NAME="$(stack_output "$DR_REGION" 05-dr-region-s3-destination ReplicaBucketName)"

# The primary layers need the DR outputs; skip the check when ONLY targets a DR layer.
if [[ -z "${ONLY:-}" || "${ONLY}" == *primary-region* ]]; then
  for v in DR_VAULT_ARN DR_KMS_KEY_ARN REPLICA_BUCKET_ARN REPLICA_BUCKET_NAME; do
    if [[ -z "${!v}" || "${!v}" == "None" ]]; then
      echo "Could not read $v from the DR Region stacks; deploy layers 00 and 05 first." >&2
      exit 1
    fi
  done
fi

# --- Primary Region ----------------------------------------------------------------------
deploy_stack "$PRIMARY_REGION" 10-primary-region-backup \
  "DrVaultArn=$DR_VAULT_ARN"
deploy_stack "$PRIMARY_REGION" 20-primary-region-s3-replication \
  "DestinationBucketArn=$REPLICA_BUCKET_ARN" "DestinationKmsKeyArn=$DR_KMS_KEY_ARN"
deploy_stack "$PRIMARY_REGION" 30-primary-region-observability \
  "ReplicaBucketName=$REPLICA_BUCKET_NAME"

echo "Done. $PATTERN_NAME ($ENVIRONMENT) is deployed: backups in $PRIMARY_REGION, copies in $DR_REGION."
