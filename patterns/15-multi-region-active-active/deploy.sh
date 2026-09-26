#!/usr/bin/env bash
# Deploy pattern 15 (multi-Region active-active) into two Regions, in the right order.
#
# Usage:
#   patterns/15-multi-region-active-active/deploy.sh <environment> [Key=Value ...]
#
# Examples:
#   patterns/15-multi-region-active-active/deploy.sh dev
#   PRIMARY_REGION=eu-west-1 SECONDARY_REGION=eu-central-1 patterns/15-multi-region-active-active/deploy.sh prod
#   patterns/15-multi-region-active-active/deploy.sh dev EnableCloudFront=true
#
# Environment variables:
#   PROJECT_NAME       prefix for stack names and exports (default: app-patterns)
#   PRIMARY_REGION     Region for the global table, the routing layer and the first regional copy (default: us-east-1)
#   SECONDARY_REGION   Region for the second regional copy (default: us-west-2; DR_REGION is accepted as an alias)
#   AWS_PROFILE        profile to use (default: from AWS CLI configuration)
#   ONLY=<layer>       deploy a single layer, e.g. ONLY=10-regional-stack (in every Region that layer belongs to)
#
# Order (why a generic one-Region script cannot do this):
#   1. 00-global-table      primary Region only     creates the replica in the secondary Region too
#   2. 10-regional-stack    primary, then secondary the primary copy owns the replicated secret
#   3. 20-routing           primary Region only     needs the API hostnames of BOTH Regions (read from outputs)
#   4. 30-observability     both Regions            alarms per Region, global dashboard in each Region
#
# Parameter resolution for each layer <NN-layer>.yaml (same rules as scripts/deploy-pattern.sh):
#   1. ProjectName and Environment are always passed.
#   2. If parameters/<environment>/<NN-layer>.json exists, its entries are merged in.
#   3. If parameters/<environment>/<NN-layer>.<region>.json exists, it is merged in (per-Region values
#      such as the ACM certificate ARN of the regional custom domain).
#   4. Values derived by this script (Regions, hostnames) are merged in.
#   5. Extra Key=Value arguments on the command line override everything.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,31p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
shift
EXTRA_PARAMS=("$@")

PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"            # 15-multi-region-active-active
PATTERN_SHORT="${PATTERN_NAME#*-}"                   # multi-region-active-active
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
SECONDARY_REGION="${SECONDARY_REGION:-${DR_REGION:-us-west-2}}"

if [[ "$PRIMARY_REGION" == "$SECONDARY_REGION" ]]; then
  echo "PRIMARY_REGION and SECONDARY_REGION must differ (both are $PRIMARY_REGION)" >&2
  exit 1
fi

stack_name() { echo "${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-$1"; }

# Merge base params + optional per-layer file + optional per-layer-per-Region file + derived
# values + CLI overrides into a temp JSON file, keeping only the keys the template declares.
# The per-Region file (parameters/<env>/<layer>.<region>.json) is for values that differ by
# Region, typically the ACM certificate ARN of the regional API custom domain.
build_params() {
  local layer_file="$1" param_file="$2" region_param_file="$3" out="$4"
  shift 4
  python3 - "$layer_file" "$param_file" "$region_param_file" "$out" "$PROJECT_NAME" "$ENVIRONMENT" "$@" "${EXTRA_PARAMS[@]}" <<'PY'
import json, os, re, sys
layer, pfile, rfile, out, project, env, *extra = sys.argv[1:]
params = {"ProjectName": project, "Environment": env}
for f in (pfile, rfile):
    if os.path.exists(f):
        for item in json.load(open(f)):
            params[item["ParameterKey"]] = item["ParameterValue"]
for kv in extra:
    k, _, v = kv.partition("=")
    params[k] = v
declared = set()
m = re.search(r"^Parameters:\n(.*?)(?=^\S)", open(layer).read(), re.S | re.M)
if m:
    declared = set(re.findall(r"^  ([A-Za-z0-9]+):", m.group(1), re.M))
if declared:
    params = {k: v for k, v in params.items() if k in declared}
json.dump([{"ParameterKey": k, "ParameterValue": v} for k, v in params.items()], open(out, "w"))
PY
}

# deploy_layer <region> <layer> [Key=Value ...]
deploy_layer() {
  local region="$1" layer="$2"
  shift 2
  if [[ -n "${ONLY:-}" && "$layer" != "$ONLY" ]]; then
    return 0
  fi
  local template="$PATTERN_DIR/cloudformation/$layer.yaml"
  local param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.json"
  local region_param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.$region.json"
  local stack tmp_params
  stack="$(stack_name "$layer")"
  tmp_params="$(mktemp)"
  build_params "$template" "$param_file" "$region_param_file" "$tmp_params" "$@"

  echo "==> [$region] Deploying $stack from $template"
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

# output <region> <layer> <OutputKey>
output() {
  aws cloudformation describe-stacks --region "$1" --stack-name "$(stack_name "$2")" \
    --query "Stacks[0].Outputs[?OutputKey=='$3'].OutputValue" --output text
}

REGION_PARAMS=("PrimaryRegion=$PRIMARY_REGION" "SecondaryRegion=$SECONDARY_REGION")

# 1. Global table: once, from the primary Region. DynamoDB creates the secondary replica itself.
deploy_layer "$PRIMARY_REGION" 00-global-table "SecondaryRegion=$SECONDARY_REGION"

# 2. Regional stacks: primary first (it owns the replicated secret), then secondary.
deploy_layer "$PRIMARY_REGION" 10-regional-stack "${REGION_PARAMS[@]}"
deploy_layer "$SECONDARY_REGION" 10-regional-stack "${REGION_PARAMS[@]}"

# 3. Routing: needs the regional API hostnames (and custom domain aliases, when configured).
PRIMARY_API="$(output "$PRIMARY_REGION" 10-regional-stack ApiDomainName)"
SECONDARY_API="$(output "$SECONDARY_REGION" 10-regional-stack ApiDomainName)"
ROUTING_PARAMS=("${REGION_PARAMS[@]}" "PrimaryApiDomainName=$PRIMARY_API" "SecondaryApiDomainName=$SECONDARY_API")
# add_alias_params <Primary|Secondary> <region>: pass the custom-domain alias targets when layer 10
# was deployed with ApiDomainName/CertificateArn (outputs are "none" otherwise).
add_alias_params() {
  local dn hz
  dn="$(output "$2" 10-regional-stack CustomDomainRegionalDomainName)"
  hz="$(output "$2" 10-regional-stack CustomDomainRegionalHostedZoneId)"
  if [[ -n "$dn" && "$dn" != "none" ]]; then
    ROUTING_PARAMS+=("$1RegionalDomainName=$dn" "$1RegionalHostedZoneId=$hz")
  fi
}
add_alias_params Primary "$PRIMARY_REGION"
add_alias_params Secondary "$SECONDARY_REGION"
deploy_layer "$PRIMARY_REGION" 20-routing "${ROUTING_PARAMS[@]}"

# 4. Observability in both Regions.
deploy_layer "$PRIMARY_REGION" 30-observability "${REGION_PARAMS[@]}"
deploy_layer "$SECONDARY_REGION" 30-observability "${REGION_PARAMS[@]}"

cat <<EOF

Done. $PATTERN_NAME ($ENVIRONMENT) is deployed in $PRIMARY_REGION (primary) and $SECONDARY_REGION (secondary).

  Health, primary:   https://$PRIMARY_API/$(output "$PRIMARY_REGION" 10-regional-stack ApiStageName)/health
  Health, secondary: https://$SECONDARY_API/$(output "$SECONDARY_REGION" 10-regional-stack ApiStageName)/health
  Global URL:        $(output "$PRIMARY_REGION" 20-routing ApiUrl)
  Dashboard:         $(output "$PRIMARY_REGION" 30-observability DashboardUrl)
EOF
