# The relay — why it exists, and how to run yours

AgentCoffeeBreak delivers a fired wait as a **signed webhook**: a POST with
fixed HMAC headers (`webhook-id`, `webhook-timestamp`, `webhook-signature`)
and a fixed JSON body. GitHub's `repository_dispatch` endpoint wants an
`Authorization` header and an `{ "event_type": … }` body. A generic webhook
cannot change its own shape — so the dispatch is fired by a tiny endpoint
that **you** run and **you** control: the relay.

```
your workflow ──registers wait──▶ AgentCoffeeBreak
     │                                 │ wait fires
     │ arms relay (job id + token)     ▼
     └──────────────▶ YOUR relay ◀── signed webhook
                          │ verifies signature with AgentCoffeeBreak
                          ▼
                   repository_dispatch ──▶ your resume workflow starts
```

**Your GitHub token never touches AgentCoffeeBreak.** It travels from your
workflow to your relay, is stored there (in the relay's own Durable
Object storage) for exactly one purpose — one dispatch POST to your repository —
and is deleted after the dispatch. AgentCoffeeBreak only ever holds the
webhook URL you registered.

## Deploy yours (about five minutes, $0)

You need a free Cloudflare account. Any other always-on HTTPS endpoint that
runs the same logic works too — the worker is one file, no dependencies.

```bash
cp relay/wrangler.toml.example relay/wrangler.toml   # give the worker your own name
cd relay
npx wrangler secret put RELAY_KEY                    # invent a long random string
npx wrangler deploy                                  # prints your relay URL
```

The arm records and logs live in a Durable Object that ships with the
worker (declared in `wrangler.toml`) — there is nothing else to
provision: no KV namespace, no database.

Then pass two inputs to the action (the key from a secret, never in plain
text in a workflow you share):

```yaml
relay-url: https://wait-and-wake-relay.<your-subdomain>.workers.dev
relay-key: ${{ secrets.WAIT_AND_WAKE_RELAY_KEY }}
```

## Which token should the relay fire with?

The action's `github-token` input defaults to `${{ github.token }}` — the
workflow's own token. Two facts about it:

- It can fire a `repository_dispatch` **on its own repository**, and a
  dispatch fired with it **does** start new workflow runs (GitHub documents
  `workflow_dispatch` and `repository_dispatch` as the two exceptions to
  its "the workflow token does not trigger runs" rule). Your workflow may
  need `permissions: contents: write` for the token to be allowed to call
  the endpoint — the examples set it.
- It **expires when the registering job ends** (at the latest after
  24 hours). For a wait longer than that, the token is dead before the
  wait fires. In that case pass a personal access token from a secret
  instead: a fine-grained token with access to your repository and the
  **Contents: write** permission is enough for a dispatch.

## Prefer not to run anything?

Use the polling resume instead — no relay, no token handover at all. A
companion workflow (scheduled, or dispatched by hand) runs
[`poll.sh`](../poll.sh) with your AgentCoffeeBreak client credentials and
continues when the job has fired. The price is latency: GitHub schedules
run at best every five minutes and are best-effort. See
[`examples/wait-and-poll.yml`](../examples/wait-and-poll.yml).

## Debugging

Every arm, verification and dispatch is logged per job. With your relay
key you can read it back:

```bash
curl -H "x-relay-key: <your key>" https://<your relay>/log/<acb job id>
```
