#!/usr/bin/env bash
# Deploy pattern 16 (cell-based architecture): control plane, N cells in waves, router, observability.
#
# Usage:
#   patterns/16-cell-based-architecture/deploy.sh <environment> [Key=Value ...]
#
# Examples:
#   patterns/16-cell-based-architecture/deploy.sh dev                       # control plane + 2 cells + router
#   CELL_COUNT=4 patterns/16-cell-based-architecture/deploy.sh dev          # 4 cells
#   CELLS="cell-03" ONLY=10-cell patterns/16-cell-based-architecture/deploy.sh dev   # add or update one cell
#   BAKE_SECONDS=300 patterns/16-cell-based-architecture/deploy.sh prod CodeRevision=7   # wave deployment
#
# Environment variables:
#   PROJECT_NAME    prefix for stack names and exports (default: app-patterns)
#   AWS_REGION      Region to deploy to (default: from AWS CLI configuration)
#   AWS_PROFILE     profile to use (default: from AWS CLI configuration)
#   CELL_COUNT      number of cells, named cell-01 .. cell-NN (default: 2)
#   CELLS           explicit space-separated cell ids; overrides CELL_COUNT (e.g. "cell-01 cell-03")
#   BAKE_SECONDS    pause between cells after a cell passes its health check (default: 0). This is the
#                   "bake time" of a deployment wave: watch the cell's alarms before touching the next one.
#   ONLY=<layer>    deploy a single layer: 00-control-plane | 10-cell | 20-router | 30-observability
#
# Why a pattern-local script: the generic scripts/deploy-pattern.sh deploys each template once, and
# 10-cell.yaml has to be deployed once PER CELL, one cell at a time, with a health check in between.
#
# Parameter resolution for each layer <NN-layer>.yaml (same rules as scripts/deploy-pattern.sh):
#   1. ProjectName and Environment are always passed (and CellId for cells).
#   2. If parameters/<environment>/<NN-layer>.json exists, its entries are merged in.
#   3. For cells, parameters/<environment>/10-cell.<cell-id>.json is merged in too (per-cell caps).
#   4. Extra Key=Value arguments on the command line override everything.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  sed -n '2,30p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
shift
EXTRA_PARAMS=("$@")

PATTERN_DIR="$(cd "$(dirname "$0")" && pwd)"
PATTERN_NAME="$(basename "$PATTERN_DIR")"            # 16-cell-based-architecture
PATTERN_SHORT="${PATTERN_NAME#*-}"                   # cell-based-architecture
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
CELL_COUNT="${CELL_COUNT:-2}"
BAKE_SECONDS="${BAKE_SECONDS:-0}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")

if [[ -z "${CELLS:-}" ]]; then
  CELLS=""
  for ((i = 1; i <= CELL_COUNT; i++)); do
    CELLS+="$(printf 'cell-%02d ' "$i")"
  done
fi

# Merge base params + optional per-layer file + optional per-cell file + CLI overrides into a temp
# JSON file, keeping only the keys the template declares.
build_params() {
  local layer_file="$1" param_file="$2" cell_param_file="$3" out="$4"
  shift 4
  python3 - "$layer_file" "$param_file" "$cell_param_file" "$out" "$PROJECT_NAME" "$ENVIRONMENT" "$@" "${EXTRA_PARAMS[@]}" <<'PY'
import json, os, re, sys
layer, pfile, cfile, out, project, env, *extra = sys.argv[1:]
params = {"ProjectName": project, "Environment": env}
for f in (pfile, cfile):
    if f and os.path.exists(f):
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

# deploy_stack <stack-name> <layer> <cell-id-or-empty> [Key=Value ...]
deploy_stack() {
  local stack="$1" layer="$2" cell="$3"
  shift 3
  local template="$PATTERN_DIR/cloudformation/$layer.yaml"
  local param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.json"
  local cell_param_file=""
  [[ -n "$cell" ]] && cell_param_file="$PATTERN_DIR/parameters/$ENVIRONMENT/$layer.$cell.json"
  local tmp_params
  tmp_params="$(mktemp)"
  build_params "$template" "$param_file" "$cell_param_file" "$tmp_params" "$@"

  echo "==> Deploying $stack from $template"
  aws cloudformation deploy "${REGION_ARGS[@]}" \
    --stack-name "$stack" \
    --template-file "$template" \
    --parameter-overrides "file://$tmp_params" \
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --tags Project="$PROJECT_NAME" Environment="$ENVIRONMENT" Pattern="$PATTERN_NAME" ManagedBy=cloudformation \
    --no-fail-on-empty-changeset
  rm -f "$tmp_params"

  echo "    Outputs:"
  aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$stack" \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table || true
}

# output <stack-name> <OutputKey>
output() {
  aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

# wait_healthy <url>: up to 12 x 10 s for a 200 from the cell's /health. A cell that does not come
# up healthy stops the wave: the remaining cells keep running the previous revision.
wait_healthy() {
  local url="$1" i
  for i in $(seq 1 12); do
    if curl -sf -o /dev/null --max-time 10 "$url"; then
      echo "    healthy: $url"
      return 0
    fi
    echo "    waiting for $url ($i/12)"
    sleep 10
  done
  echo "Cell did not become healthy: $url. Stopping the wave." >&2
  return 1
}

wants() { [[ -z "${ONLY:-}" || "$ONLY" == "$1" ]]; }

BASE="${PROJECT_NAME}-${ENVIRONMENT}-${PATTERN_SHORT}"

# 1. Control plane: mapping table, registry and onboarding functions, topic, key.
wants 00-control-plane && deploy_stack "$BASE-00-control-plane" 00-control-plane ""

# 2. Cells, one at a time (deployment waves). Each cell registers itself in the mapping table
#    through the custom resource, then must answer /health before the next cell is touched.
if wants 10-cell; then
  for cell in $CELLS; do
    deploy_stack "$BASE-10-cell-$cell" 10-cell "$cell" "CellId=$cell"
    wait_healthy "$(output "$BASE-10-cell-$cell" CellHealthUrl)"
    if [[ "$BAKE_SECONDS" -gt 0 ]]; then
      echo "    baking $cell for ${BAKE_SECONDS}s (watch alarm ${PROJECT_NAME}-${ENVIRONMENT}-CELL-UNHEALTHY-$cell before the next cell)"
      sleep "$BAKE_SECONDS"
    fi
  done
fi

# 3. Router and 4. fleet observability.
wants 20-router && deploy_stack "$BASE-20-router" 20-router ""
wants 30-observability && deploy_stack "$BASE-30-observability" 30-observability ""

cat <<EOF

Done. $PATTERN_NAME ($ENVIRONMENT) is deployed with cells: $CELLS

  Router URL:        $(output "$BASE-20-router" RouterUrl 2>/dev/null || echo "(router not deployed)")
  Fleet dashboard:   $(output "$BASE-30-observability" FleetDashboardUrl 2>/dev/null || echo "(observability not deployed)")
  Onboard a tenant:  aws lambda invoke ${REGION_ARGS[*]} --function-name ${PROJECT_NAME}-${ENVIRONMENT}-onboarding \\
                       --cli-binary-format raw-in-base64-out --payload '{"tenantId":"acme"}' /dev/stdout
EOF
