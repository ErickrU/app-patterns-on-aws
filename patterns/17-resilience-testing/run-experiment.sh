#!/usr/bin/env bash
# Start one of the pattern's FIS experiments and follow it until it ends.
#
# Usage:
#   patterns/17-resilience-testing/run-experiment.sh <environment> <a|b|c|d|e> [--no-wait]
#
#   a  stop (or terminate) the instances of one AZ
#   b  CPU stress on one instance (SSM)
#   c  network latency on one instance (SSM)
#   d  RDS reboot with failover (plain reboot in dev)
#   e  AZ power interruption (subnets cut off + instances stopped + RDS failover in prod)
#
# Environment variables: PROJECT_NAME (default app-patterns), AWS_REGION, AWS_PROFILE
#
# Before starting, the script refuses to run while the steady-state alarm is not OK: an experiment
# on a system that is already unhealthy proves nothing and hides the real incident.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  sed -n '2,16p' "$0"
  exit 1
fi

ENVIRONMENT="$1"
LETTER="$2"
WAIT="${3:-}"
PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")
BASE="${PROJECT_NAME}-${ENVIRONMENT}-resilience-testing"

case "$LETTER" in
  a) OUTPUT_KEY=StopAzInstancesExperimentId ;;
  b) OUTPUT_KEY=CpuStressExperimentId ;;
  c) OUTPUT_KEY=NetworkLatencyExperimentId ;;
  d) OUTPUT_KEY=RdsFailoverExperimentId ;;
  e) OUTPUT_KEY=AzPowerInterruptionExperimentId ;;
  *) echo "Unknown experiment '$LETTER' (use a, b, c, d or e)" >&2; exit 1 ;;
esac

output() {
  aws cloudformation describe-stacks "${REGION_ARGS[@]}" --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

TEMPLATE_ID="$(output "$BASE-20-experiments" "$OUTPUT_KEY")"
ALARM_NAME="$(output "$BASE-10-guardrails" SteadyStateAlarmName)"
DASHBOARD="$(output "$BASE-30-observability" DashboardUrl 2>/dev/null || true)"

STATE="$(aws cloudwatch describe-alarms "${REGION_ARGS[@]}" --alarm-names "$ALARM_NAME" --alarm-types CompositeAlarm \
  --query 'CompositeAlarms[0].StateValue' --output text)"
if [[ "$STATE" != "OK" ]]; then
  echo "Steady-state alarm $ALARM_NAME is $STATE, not OK. Fix the system first; do not experiment on a sick one." >&2
  exit 1
fi

echo "==> Hypothesis check passed ($ALARM_NAME is OK). Starting experiment $LETTER (template $TEMPLATE_ID)"
EXPERIMENT_ID="$(aws fis start-experiment "${REGION_ARGS[@]}" --experiment-template-id "$TEMPLATE_ID" \
  --tags "Trigger=run-experiment.sh,Environment=$ENVIRONMENT" \
  --query 'experiment.id' --output text)"
echo "    experiment id: $EXPERIMENT_ID"
[[ -n "$DASHBOARD" ]] && echo "    dashboard:     $DASHBOARD"

if [[ "$WAIT" == "--no-wait" ]]; then
  echo "Not waiting. Follow it with: aws fis get-experiment --id $EXPERIMENT_ID"
  exit 0
fi

# Poll until a terminal state. Stop it yourself at any time with: aws fis stop-experiment --id <id>
while true; do
  read -r STATUS REASON < <(aws fis get-experiment "${REGION_ARGS[@]}" --id "$EXPERIMENT_ID" \
    --query 'experiment.state.[status, reason]' --output text)
  printf '    %s  %s  %s\n' "$(date -u +%H:%M:%S)" "$STATUS" "${REASON:-}"
  case "$STATUS" in
    completed|stopped|failed) break ;;
  esac
  sleep 15
done

echo "==> Experiment $EXPERIMENT_ID ended with status: $STATUS"
echo "    Actions:"
aws fis get-experiment "${REGION_ARGS[@]}" --id "$EXPERIMENT_ID" \
  --query 'experiment.actions.*.[actionId, state.status, state.reason]' --output table || true
echo "    Steady-state alarm now: $(aws cloudwatch describe-alarms "${REGION_ARGS[@]}" --alarm-names "$ALARM_NAME" --alarm-types CompositeAlarm --query 'CompositeAlarms[0].StateValue' --output text)"
if [[ "$STATUS" == "stopped" ]]; then
  echo "    stopped = a guardrail (or a human) intervened. That is a finding, not a failure of the game day. Write it down."
fi
