#!/usr/bin/env bash
# wait-and-wake — polling resume helper.
# Polls an AgentCoffeeBreak job until it fires. Use it in a companion
# workflow (scheduled, or dispatched by hand) when you do not run a relay:
# the workflow that finds the job fired simply continues with your steps.
#
# Required environment:
#   JOB_ID            the AgentCoffeeBreak job id (output of the action)
#   ACB_CLIENT_ID     your AgentCoffeeBreak client id
#   ACB_CLIENT_SECRET your AgentCoffeeBreak client secret
# Optional environment:
#   ACB_ENDPOINT      default https://agentcoffeebreak.com
#   POLL_INTERVAL     seconds between checks (default 20)
#   POLL_TIMEOUT      give up after this many seconds (default 1500)
# Exit codes: 0 = fired (job JSON on stdout), 1 = job ended without
# firing or credentials missing, 2 = timeout.
set -euo pipefail

ACB_ENDPOINT="${ACB_ENDPOINT:-https://agentcoffeebreak.com}"
ACB_ENDPOINT="${ACB_ENDPOINT%/}"
INTERVAL="${POLL_INTERVAL:-20}"
TIMEOUT="${POLL_TIMEOUT:-1500}"

[ -n "${JOB_ID:-}" ] || { echo "JOB_ID is required" >&2; exit 1; }
[ -n "${ACB_CLIENT_ID:-}" ] || { echo "ACB_CLIENT_ID is required" >&2; exit 1; }
[ -n "${ACB_CLIENT_SECRET:-}" ] || { echo "ACB_CLIENT_SECRET is required" >&2; exit 1; }

deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
  RESP=$(curl -sS "${ACB_ENDPOINT}/v1/jobs/${JOB_ID}" \
    -H "x-client-id: ${ACB_CLIENT_ID}" \
    -H "x-client-secret: ${ACB_CLIENT_SECRET}" \
    -H 'user-agent: wait-and-wake-action/1.0.0 (+https://github.com/AgentCoffeeBreak/wait-and-wake-action)') \
    || { echo "could not reach ${ACB_ENDPOINT}" >&2; exit 1; }
  STATUS=$(printf '%s' "$RESP" | jq -r '.job.status // .status // empty')
  case "$STATUS" in
    fired)
      printf '%s\n' "$RESP" | jq -c '.job // .'
      exit 0
      ;;
    cancelled|dead_letter|paused)
      echo "job ${JOB_ID} ended with status '${STATUS}' without firing" >&2
      exit 1
      ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "job ${JOB_ID} not fired after ${TIMEOUT}s (last status: ${STATUS:-unknown})" >&2
    exit 2
  fi
  sleep "$INTERVAL"
done
