# Wait and Wake — a durable wait for GitHub Actions

**Your workflow should not burn a hosted runner just to wait.**

A GitHub-hosted job that has to pause — for a bake window, a rate-limit
reset, an external approval, a deployment on the other side of the world —
holds its runner the whole time, and GitHub kills the job after
**6 hours** regardless. So long waits get split into cron polls, sleep
loops and prayer.

This action ends the step instead. It registers the wait as a durable
timer with [AgentCoffeeBreak](https://agentcoffeebreak.com) and exits
green in seconds. The wait lives outside your workflow. When it is over,
your workflow resumes — either through a `repository_dispatch` fired by a
tiny relay that **you** run, or through a polling companion workflow.
Hours or days cost the same as ninety seconds: nothing on your runner.

## Quick start (dispatch resume)

```yaml
jobs:
  start-and-wait:
    runs-on: ubuntu-latest
    permissions:
      contents: write   # lets the workflow token fire the resume dispatch (see "Tokens", below)
    steps:
      - uses: AgentCoffeeBreak/wait-and-wake-action@v1
        with:
          duration: '2h'                    # or: at: '2027-01-01T09:00:00Z'
          event-type: 'acb-wake'
          relay-url: ${{ vars.WAIT_AND_WAKE_RELAY_URL }}
          relay-key: ${{ secrets.WAIT_AND_WAKE_RELAY_KEY }}
```

```yaml
# .github/workflows/resume.yml
on:
  repository_dispatch:
    types: [acb-wake]
jobs:
  resume:
    runs-on: ubuntu-latest
    steps:
      - run: echo "Woken by job ${{ github.event.client_payload.acb_job_id }} — continue here."
```

One-time setup: deploy the relay (five minutes, free — see
[`relay/`](relay/README.md)) and, after the first run, save the
AgentCoffeeBreak client id and secret it prints once as the
`ACB_CLIENT_ID` / `ACB_CLIENT_SECRET` repository secrets.

No relay? The polling pattern needs no infrastructure at all — see
[`examples/wait-and-poll.yml`](examples/wait-and-poll.yml).

## Inputs

| Input | Default | What it does |
|---|---|---|
| `duration` | — | Wait length: seconds, or `90s` / `30m` / `2h` / `1d`. Either this or `at`. |
| `at` | — | Absolute UTC wake time (ISO 8601). Either this or `duration`. |
| `event-type` | `acb-wake` | The `repository_dispatch` type your resume workflow listens for. |
| `message` | — | Note stored on the timer and delivered with the wake-up. |
| `relay-url` | — | Base URL of **your** relay. Empty = polling resume. |
| `relay-key` | — | The key you chose when deploying your relay (pass from a secret). |
| `github-token` | `${{ github.token }}` | Token your relay fires the one dispatch with. See "Tokens". |
| `acb-endpoint` | `https://agentcoffeebreak.com` | AgentCoffeeBreak base URL. |
| `acb-client-id` / `acb-client-secret` | — | Your AgentCoffeeBreak credentials (from secrets). Empty on the first run: a stable id is derived from your repository name and the issued secret is printed once in the step summary. |

Outputs: `job-id`, `due-at`, `client-id`.

## What the token does — and what it never does

The dispatch that resumes you needs a GitHub token, and only **you** can
provide one. So the flow is explicit about where it goes:

1. The action hands the token to **your relay** (never to
   AgentCoffeeBreak), together with the job id, your repository name and
   the event type.
2. Your relay stores that arm record until the wait fires, then uses the
   token for **exactly one call**: `POST /repos/<your repo>/dispatches`.
   The record is deleted right after.
3. AgentCoffeeBreak's part is only this: when the wait fires, it sends
   its standard signed webhook to the relay URL the action registered.
   It never receives, stores or sees your GitHub token, and it cannot
   call GitHub itself — its webhook shape is fixed, and GitHub's
   dispatch endpoint needs an Authorization header a webhook cannot set.
   That is precisely why the relay is yours.

Two token facts worth knowing:

- The default `${{ github.token }}` **can** fire a `repository_dispatch`
  on its own repository, and such a dispatch **does** start new workflow
  runs (it is one of GitHub's two documented exceptions). It may need
  `permissions: contents: write` in the registering workflow.
- The workflow token **expires when the registering job ends** (24 hours
  at the latest). For longer waits, pass a PAT from a secret instead —
  a fine-grained token with Contents: write on your repository is
  enough.

## Why a composite action?

This action is a composite action — a bash script (`register.sh`) and no
compiled bundle. There is no `dist/` to rebuild, no Node version to pin,
nothing between you and the code that runs with your token: read the one
script, it is the whole product. `curl` and `jq` are preinstalled on
GitHub-hosted runners.

## Honest limits

- **Price.** A timer costs $0.005 at AgentCoffeeBreak; the first
  **5 jobs per client are free**. One client id covers one repository, so
  your first five waits are free and a wait after that needs a funded
  client — the action surfaces the service's own refusal text if the
  free tier is spent and no balance is there. No card, no subscription.
- **Fire precision.** A plain timer is fired by AgentCoffeeBreak's
  one-minute sweep, so the wake can land up to a minute after the due
  time. If you need the exact second, that is a different product
  (AgentCoffeeBreak's precision timer), not this action.
- **Delivery.** The webhook delivery retries with backoff for about
  eight hours if your relay is down; after that the result stays
  readable by polling. The polling resume is the always-available
  fallback.
- **The relay is yours.** If your relay is deleted, the dispatch resume
  is gone with it; the wait itself still fires and stays readable.

## What AgentCoffeeBreak is

A waiting service for agents and automation: durable timers, watches and
wake-up calls that live outside your session, delivered by signed webhook
or read back by polling, each with a signed receipt. "You rest. We work."
— [agentcoffeebreak.com](https://agentcoffeebreak.com)

## License

MIT — see [LICENSE](LICENSE).
