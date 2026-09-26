#!/usr/bin/env bash
# Lint CloudFormation templates with cfn-lint.
#
# Usage:
#   scripts/lint.sh                 # all templates in the repository
#   scripts/lint.sh patterns/01-three-tier-web-app
#
# Installs cfn-lint into a local virtualenv (.venv) if it is not on PATH.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:-$ROOT/patterns}"

if command -v cfn-lint >/dev/null 2>&1; then
  CFN_LINT="cfn-lint"
else
  if [[ ! -x "$ROOT/.venv/bin/cfn-lint" ]]; then
    echo "cfn-lint not found; installing into $ROOT/.venv"
    python3 -m venv "$ROOT/.venv"
    "$ROOT/.venv/bin/pip" install --quiet cfn-lint
  fi
  CFN_LINT="$ROOT/.venv/bin/cfn-lint"
fi

TEMPLATES=$(find "$TARGET" -path '*/cloudformation/*.yaml' | sort)
if [[ -z "$TEMPLATES" ]]; then
  echo "No templates found under $TARGET"
  exit 1
fi

echo "Linting $(echo "$TEMPLATES" | wc -l | tr -d ' ') templates"
# shellcheck disable=SC2086
"$CFN_LINT" --config-file "$ROOT/.cfnlintrc.yaml" $TEMPLATES
echo "All templates passed cfn-lint."
