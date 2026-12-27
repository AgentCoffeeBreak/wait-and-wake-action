#!/usr/bin/env bash
# wait-and-wake — register a durable timer with AgentCoffeeBreak and end
# this step green in seconds. The wait lives at AgentCoffeeBreak, not on
# this runner. When it fires, AgentCoffeeBreak sends a signed webhook to
# YOUR relay (if configured), and your relay fires the repository_dispatch
# that resumes your workflow. AgentCoffeeBreak itself never receives or
# stores your GitHub token — see README.md, "What the token does".
set -euo pipefail

ACB_ENDPOINT="${INPUT_ACB_ENDPOINT:-https://agentcoffeebreak.com}"
ACB_ENDPOINT="${ACB_ENDPOINT%/}"
EVENT_TYPE="${INPUT_EVENT_TYPE:-acb-wake}"
RELAY_URL="${INPUT_RELAY_URL:-}"
RELAY_URL="${RELAY_URL%/}"
RELAY_KEY="${INPUT_RELAY_KEY:-}"
GH_TOKEN="${INPUT_GITHUB_TOKEN:-}"
UA="wait-and-wake-action/1.0.0 (+https://github.com/AgentCoffeeBreak/wait-and-wake-action)"

fail() { echo "::error title=wait-and-wake::$*" >&2; exit 1; }
note() { echo "::notice title=wait-and-wake::$*"; }

command -v jq >/dev/null 2>&1 || fail "jq is required (it is preinstalled on GitHub-hosted runners)."
command -v curl >/dev/null 2>&1 || fail "curl is required (it is preinstalled on GitHub-hosted runners)."

# --- when should the wait fire? -------------------------------------------
BODY='{}'
if [ -n "${INPUT_DURATION:-}" ]; then
  d="${INPUT_DURATION}"
  if [[ "$d" =~ ^[0-9]+$ ]]; then
    secs="$d"
  elif [[ "$d" =~ ^([0-9]+)([smhd])$ ]]; then
    n="${BASH_REMATCH[1]}"; u="${BASH_REMATCH[2]}"
    case "$u" in
      s) secs="$n" ;;
      m) secs=$((n * 60)) ;;
      h) secs=$((n * 3600)) ;;
      d) secs=$((n * 86400)) ;;
    esac
  else
    fail "duration '$d' is not understood — use seconds or a suffix: 90s, 30m, 2h, 1d."
  fi
  [ "$secs" -ge 5 ] || fail "duration must be at least 5 seconds."
  BODY=$(jq -n --argjson s "$secs" '{in_seconds: $s}')
elif [ -n "${INPUT_AT:-}" ]; then
  BODY=$(jq -n --arg at "${INPUT_AT}" '{due_at: $at}')
else
  fail "give either the duration or the at input."
fi

# --- which AgentCoffeeBreak client are we? --------------------------------
# The marker that makes this wait attributable in AgentCoffeeBreak's data:
# a stable, self-chosen client id derived from the repository. First sight
# registers it and the service issues the client secret exactly once.
CLIENT_ID="${INPUT_ACB_CLIENT_ID:-}"
if [ -z "$CLIENT_ID" ]; then
  raw="gha-${GITHUB_REPOSITORY:-unknown}"
  CLIENT_ID=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | cut -c1-63)
fi
CLIENT_SECRET="${INPUT_ACB_CLIENT_SECRET:-}"

# --- register the timer ----------------------------------------------------
MSG="[wait-and-wake] ${INPUT_MESSAGE:-} repo=${GITHUB_REPOSITORY:-} run=${GITHUB_RUN_ID:-} event=${EVENT_TYPE}"
IDEM=$(printf '%s-%s-%s' "${GITHUB_REPOSITORY:-}" "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-1}" | tr -c 'a-zA-Z0-9-' '-')

if [ -n "$RELAY_URL" ]; then
  [ -n "$RELAY_KEY" ] || fail "relay-url is set but relay-key is empty — set both, or drop relay-url to use the polling resume."
  HOOK_URL="${RELAY_URL}/hook/${RELAY_KEY}"
  BODY=$(printf '%s' "$BODY" | jq --arg m "$MSG" --arg w "$HOOK_URL" --arg k "$IDEM" \
    '. + {message: $m, webhook_url: $w, immediate_delivery: true, idempotency_key: $k}')
else
  BODY=$(printf '%s' "$BODY" | jq --arg m "$MSG" --arg k "$IDEM" \
    '. + {message: $m, idempotency_key: $k}')
fi

AUTH_HEADERS=(-H "x-client-id: ${CLIENT_ID}")
if [ -n "$CLIENT_SECRET" ]; then
  AUTH_HEADERS+=(-H "x-client-secret: ${CLIENT_SECRET}")
fi

RESP=$(curl -sS -w $'\n%{http_code}' -X POST "${ACB_ENDPOINT}/v1/timers" \
  -H 'content-type: application/json' \
  -H "user-agent: ${UA}" \
  "${AUTH_HEADERS[@]}" \
  --data "$BODY") || fail "could not reach ${ACB_ENDPOINT} — network error."
HTTP_CODE="${RESP##*$'\n'}"
JSON="${RESP%$'\n'*}"

if [ "$HTTP_CODE" != "201" ]; then
  ERR=$(printf '%s' "$JSON" | jq -r '.error // .message // "unknown error"' 2>/dev/null || printf '%s' "$JSON")
  fail "AgentCoffeeBreak refused the wait (HTTP ${HTTP_CODE}): ${ERR}"
fi

JOB_ID=$(printf '%s' "$JSON" | jq -r '.job_id // .job.id // empty')
DUE_AT=$(printf '%s' "$JSON" | jq -r '.job.due_at // empty')
ISSUED_SECRET=$(printf '%s' "$JSON" | jq -r '.client_secret // empty')
[ -n "$JOB_ID" ] || fail "AgentCoffeeBreak answered 201 but without a job id: ${JSON}"

# --- arm the relay (dispatch mode) -----------------------------------------
MODE="poll"
if [ -n "$RELAY_URL" ]; then
  MODE="dispatch"
  if [ -z "$GH_TOKEN" ]; then
    fail "relay-url is set but no github-token is available to arm the relay with. The wait IS registered (job ${JOB_ID}) but nothing will resume your workflow. Pass the github-token input, or remove relay-url and resume by polling."
  fi
  EFFECTIVE_SECRET="${CLIENT_SECRET:-$ISSUED_SECRET}"
  ARM_BODY=$(jq -n \
    --arg job "$JOB_ID" --arg repo "${GITHUB_REPOSITORY:-}" --arg ev "$EVENT_TYPE" \
    --arg tok "$GH_TOKEN" --arg cid "$CLIENT_ID" --arg cs "$EFFECTIVE_SECRET" --arg due "$DUE_AT" \
    '{job_id: $job, repo: $repo, event_type: $ev, token: $tok, acb_client_id: $cid, acb_client_secret: $cs, due_at: $due}')
  ARM_RESP=$(curl -sS -w $'\n%{http_code}' -X POST "${RELAY_URL}/arm" \
    -H 'content-type: application/json' -H "x-relay-key: ${RELAY_KEY}" \
    --data "$ARM_BODY") || fail "the wait is registered (job ${JOB_ID}) but your relay could not be reached to arm it — the resume will NOT fire. Check relay-url."
  ARM_CODE="${ARM_RESP##*$'\n'}"
  if [ "$ARM_CODE" != "200" ]; then
    fail "the wait is registered (job ${JOB_ID}) but your relay refused the arming (HTTP ${ARM_CODE}): ${ARM_RESP%$'\n'*}. The resume will NOT fire — fix the relay or cancel the job."
  fi
fi

# --- outputs + summary -------------------------------------------------------
{
  echo "job-id=${JOB_ID}"
  echo "due-at=${DUE_AT}"
  echo "client-id=${CLIENT_ID}"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"

{
  echo "### ⏰ Wait registered — this step can end now"
  echo ""
  echo "- **AgentCoffeeBreak job:** \`${JOB_ID}\`"
  echo "- **Fires at (UTC):** ${DUE_AT}"
  echo "- **Resume mode:** ${MODE}"
  if [ "$MODE" = "dispatch" ]; then
    echo "- **Resume event:** \`repository_dispatch\` type \`${EVENT_TYPE}\` (fired by YOUR relay when the wait is over)"
  else
    echo "- **Resume:** poll \`GET ${ACB_ENDPOINT}/v1/jobs/${JOB_ID}\` — see \`examples/wait-and-poll.yml\` in the action repository."
  fi
  if [ -n "$ISSUED_SECRET" ]; then
    echo ""
    echo "> **First run for this repository — save your AgentCoffeeBreak credentials now.**"
    echo "> The service issued this client secret exactly once. Store both values as repository secrets"
    echo "> (\`ACB_CLIENT_ID\` / \`ACB_CLIENT_SECRET\`) and pass them as the \`acb-client-id\` / \`acb-client-secret\` inputs from the next run on."
    echo ">"
    echo "> - client id: \`${CLIENT_ID}\`"
    echo "> - client secret: \`${ISSUED_SECRET}\`"
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"

note "Wait ${JOB_ID} registered; fires at ${DUE_AT} (UTC). Resume mode: ${MODE}. This step ends green now — the wait lives at AgentCoffeeBreak, not on this runner."
