#!/usr/bin/env bash
# Deploy pattern 13 (DR: pilot light) into two Regions, in dependency order.
#
# Usage:
#   patterns/13-dr-pilot-light/deploy.sh <environment> [Key=Value ...]
#
# Examples:
#   patterns/13-dr-pilot-light/deploy.sh dev
#   PRIMARY_REGION=eu-west-1 DR_REGION=eu-central-1 patterns/13-dr-pilot-light/deploy.sh prod
#   patterns/13-dr-pilot-light/deploy.sh prod HostedZoneId=Z0123456789ABCDEFGHIJ DomainName=app.example.com
#   ONLY=40-dr-failover-automation patterns/13-dr-pilot-light/deploy.sh dev
#
# Environment variables:
#   PROJECT_NAME     prefix for stack names and exports (default: app-patterns)
#   PRIMARY_REGION   Region running the application (default: us-east-1)
#   DR_REGION        Region hosting the pilot light (default: us-west-2)
#   AWS_PROFILE      profile to use (default: from AWS CLI configuration)
#   ONLY=<layer>     deploy a single layer, e.g. ONLY=30-dr-pilot-light
#
# Layer -> Region mapping (file names sort into deployment order):
#   00-primary-network            PRIMARY_REGION  VPC
#   10-primary-app                PRIMARY_REGION  KMS, SNS, secret (replicated), Aurora global + primary, ALB, ASG
#   20-dr-network                 DR_REGION       VPC (10.1.0.0/16)
#   30-dr-pilot-light             DR_REGION       KMS, SNS, Aurora secondary + reader, ALB, ASG at 0
#   40-dr-failover-automation     DR_REGION       Route 53 health check/records, SSM runbook, alarms, dashboard
#
# Cross-Region wiring: outputs of the primary app stack (GlobalClusterIdentifier, DbSecretName,
# DbEngineVersion, DbClusterArn, AlbDnsName, AlbCanonicalHostedZoneId, AlbFullName) are read with
# describe-stacks and passed as parameters to the DR stacks. The Aurora secondary cluster can only
# be created after the global cluster exists, which is why the primary stacks go first.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,29p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
shift
EXTRA_PARAMS=("$@")

PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"          # 13-dr-pilot-light
PATTERN_SHORT="${PATTERN_NAME#*-}"                  # dr-pilot-light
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

require_values() {
  local v
  for v in "$@"; do
    if [[ -z "${!v}" || "${!v}" == "None" ]]; then
      echo "Could not read $v from the primary Region stacks; deploy layers 00 and 10 first." >&2
      exit 1
    fi
  done
}

echo "Pattern $PATTERN_NAME | project=$PROJECT_NAME env=$ENVIRONMENT primary=$PRIMARY_REGION dr=$DR_REGION"

# --- Primary Region first: the DR stacks join the global database it creates -------------
deploy_stack "$PRIMARY_REGION" 00-primary-network
deploy_stack "$PRIMARY_REGION" 10-primary-app "DrRegion=$DR_REGION"

GLOBAL_CLUSTER_ID="$(stack_output "$PRIMARY_REGION" 10-primary-app GlobalClusterIdentifier)"
DB_SECRET_NAME="$(stack_output "$PRIMARY_REGION" 10-primary-app DbSecretName)"
DB_ENGINE_VERSION="$(stack_output "$PRIMARY_REGION" 10-primary-app DbEngineVersion)"
PRIMARY_CLUSTER_ARN="$(stack_output "$PRIMARY_REGION" 10-primary-app DbClusterArn)"
PRIMARY_ALB_DNS="$(stack_output "$PRIMARY_REGION" 10-primary-app AlbDnsName)"
PRIMARY_ALB_ZONE="$(stack_output "$PRIMARY_REGION" 10-primary-app AlbCanonicalHostedZoneId)"
PRIMARY_ALB_FULLNAME="$(stack_output "$PRIMARY_REGION" 10-primary-app AlbFullName)"

if [[ -z "${ONLY:-}" || "${ONLY}" == *dr-* ]]; then
  require_values GLOBAL_CLUSTER_ID DB_SECRET_NAME DB_ENGINE_VERSION PRIMARY_CLUSTER_ARN \
    PRIMARY_ALB_DNS PRIMARY_ALB_ZONE PRIMARY_ALB_FULLNAME
fi

# --- DR Region ---------------------------------------------------------------------------
deploy_stack "$DR_REGION" 20-dr-network
deploy_stack "$DR_REGION" 30-dr-pilot-light \
  "PrimaryRegion=$PRIMARY_REGION" \
  "GlobalClusterIdentifier=$GLOBAL_CLUSTER_ID" \
  "DbSecretName=$DB_SECRET_NAME" \
  "DbEngineVersion=$DB_ENGINE_VERSION"
deploy_stack "$DR_REGION" 40-dr-failover-automation \
  "PrimaryRegion=$PRIMARY_REGION" \
  "GlobalClusterIdentifier=$GLOBAL_CLUSTER_ID" \
  "PrimaryClusterArn=$PRIMARY_CLUSTER_ARN" \
  "PrimaryAlbDnsName=$PRIMARY_ALB_DNS" \
  "PrimaryAlbHostedZoneId=$PRIMARY_ALB_ZONE" \
  "PrimaryAlbFullName=$PRIMARY_ALB_FULLNAME"

echo "Done. $PATTERN_NAME ($ENVIRONMENT): application in $PRIMARY_REGION, pilot light in $DR_REGION."
echo "Failover runbook: aws ssm start-automation-execution --region $DR_REGION --document-name ${PROJECT_NAME}-${ENVIRONMENT}-dr-failover --parameters Mode=planned"
