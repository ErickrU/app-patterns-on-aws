#!/usr/bin/env bash
# Deploy every CloudFormation layer of a pattern, in lexical order.
#
# Usage:
#   scripts/deploy-pattern.sh <pattern-dir> <environment> [Key=Value ...]
#
# Examples:
#   scripts/deploy-pattern.sh patterns/01-three-tier-web-app dev
#   scripts/deploy-pattern.sh patterns/01-three-tier-web-app prod DomainName=shop.example.com
#
# Environment variables:
#   PROJECT_NAME   prefix for stack names and exports (default: app-patterns)
#   AWS_REGION     region to deploy to (default: from AWS CLI configuration)
#   AWS_PROFILE    profile to use (default: from AWS CLI configuration)
#   ONLY=<layer>   deploy a single layer, e.g. ONLY=30-compute
#
# Parameter resolution for each layer <NN-layer>.yaml:
#   1. ProjectName and Environment are always passed.
#   2. If parameters/<environment>/<NN-layer>.json exists, its entries are merged in.
#   3. Extra Key=Value arguments on the command line override everything.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  sed -n '2,20p' "$0"
  exit 1
fi

PATTERN_DIR="${1%/}"
ENVIRONMENT="$2"
shift 2
EXTRA_PARAMS=("$@")

PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
PATTERN_NAME="$(basename "$PATTERN_DIR")"
PATTERN_SHORT="${PATTERN_NAME#*-}"            # 01-three-tier-web-app -> three-tier-web-app
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")

if [[ ! -d "$PATTERN_DIR/cloudformation" ]]; then
  echo "No cloudformation/ directory in $PATTERN_DIR" >&2
  exit 1
fi

# Merge base params + optional per-layer file + CLI overrides into a temp JSON file.
build_params() {
  local layer_file="$1" param_file="$2" out="$3"
  python3 - "$layer_file" "$param_file" "$out" "$PROJECT_NAME" "$ENVIRONMENT" "${EXTRA_PARAMS[@]}" <<'PY'
import json, os, sys
layer, pfile, out, project, env, *extra = sys.argv[1:]
params = {"ProjectName": project, "Environment": env}
if os.path.exists(pfile):
    for item in json.load(open(pfile)):
        params[item["ParameterKey"]] = item["ParameterValue"]
for kv in extra:
    k, _, v = kv.partition("=")
    params[k] = v
# Only keep keys that the template actually declares, so shared overrides don't break layers.
declared = set()
try:
    import re
    text = open(layer).read()
    m = re.search(r"^Parameters:\n(.*?)(?=^\S)", text, re.S | re.M)
    if m:
        declared = set(re.findall(r"^  ([A-Za-z0-9]+):", m.group(1), re.M))
except Exception:
    pass
if declared:
    params = {k: v for k, v in params.items() if k in declared}
json.dump([{"ParameterKey": k, "ParameterValue": v} for k, v in params.items()], open(out, "w"))
PY
}

# Globs expand in lexical order, which is the deploy order (00-, 10-, 20-, ...).
for template in "$PATTERN_DIR"/cloudformation/*.yaml; do
  layer="$(basename "$template" .yaml)"
  if [[ -n "${ONLY:-}" && "$layer" != "$ONLY" ]]; then
    continue
  fi
  stack_name="${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}-${layer}"
  param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.json"
  tmp_params="$(mktemp)"
  build_params "$template" "$param_file" "$tmp_params"

  echo "==> Deploying $stack_name from $template"
  aws cloudformation deploy "${REGION_ARGS[@]}" \
    --stack-name "$stack_name" \
    --template-file "$template" \
    --parameter-overrides "file://$tmp_params" \
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --tags Project="$PROJECT_NAME" Environment="$ENVIRONMENT" Pattern="$PATTERN_NAME" ManagedBy=cloudformation \
    --no-fail-on-empty-changeset
  rm -f "$tmp_params"

  echo "    Outputs:"
  aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$stack_name" \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table || true
done

echo "Done. Stacks for $PATTERN_NAME ($ENVIRONMENT) are deployed."
