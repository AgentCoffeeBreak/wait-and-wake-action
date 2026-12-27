// wait-and-wake relay — YOUR endpoint between AgentCoffeeBreak and GitHub.
//
// Why this exists: AgentCoffeeBreak delivers a fired wait as a signed
// webhook (fixed HMAC headers, fixed body). GitHub's repository_dispatch
// endpoint wants an Authorization header and an {event_type} body — a
// shape a generic webhook cannot produce. So the dispatch is fired from
// an endpoint YOU control, holding YOUR token. AgentCoffeeBreak never
// receives, stores or sees your GitHub token; it only ever sends its
// signed webhook to the URL the action registered.
//
// Flow:
//   1. The action registers the wait at AgentCoffeeBreak with
//      webhook_url = <this worker>/hook/<RELAY_KEY>, then arms this
//      relay: POST /arm {job_id, repo, event_type, token,
//      acb_client_id, acb_client_secret, due_at}.
//      The arm record lives in a Durable Object (this worker's own
//      storage) until shortly after the wait fires. The token is used
//      for exactly one thing: one POST to /repos/<repo>/dispatches
//      for this job. Nothing else, ever.
//   2. AgentCoffeeBreak fires -> POST /hook/<RELAY_KEY> with the signed
//      webhook. The relay fetches the job from AgentCoffeeBreak with
//      your client credentials, checks the job really fired, verifies
//      the webhook's HMAC signature against the job's own webhook
//      secret, and only then fires the repository_dispatch.
//   3. Every step is written to a per-job log, readable at
//      GET /log/<job_id> with the relay key — so you can prove to
//      yourself what happened, and when.
//
// Setup: see relay/README.md. You need one secret on this worker
// (RELAY_KEY — a long random string you invent). Storage is a Durable
// Object that ships with the worker — nothing else to provision.

async function hmacHex(secret, message) {
  const key = await crypto.subtle.importKey(
    'raw', new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status, headers: { 'content-type': 'application/json' },
  });
}

// One Durable Object instance holds all arm records and logs. It exists
// so the relay is a single self-contained file: no KV namespace, no
// database, nothing else to create.
export class RelayStore {
  constructor(state, env) {
    this.state = state;
    this.env = env;
  }

  async writeLog(jobId, entry) {
    const prev = (await this.state.storage.get(`log:${jobId}`)) || { job_id: jobId, steps: [] };
    prev.steps.push({ at: new Date().toISOString(), ...entry });
    await this.state.storage.put(`log:${jobId}`, prev);
    await this.state.storage.setAlarm(Date.now() + 7 * 86400 * 1000);
  }

  async alarm() {
    // Garbage collection: drop logs older than 7 days and arm records
    // whose wait is long past. Storage is tiny; this is hygiene only.
    const all = await this.state.storage.list();
    const now = Date.now();
    for (const [k, v] of all) {
      if (k.startsWith('log:') && v?.steps?.length) {
        const last = Date.parse(v.steps[v.steps.length - 1].at);
        if (Number.isFinite(last) && now - last > 7 * 86400 * 1000) await this.state.storage.delete(k);
      }
      if (k.startsWith('arm:') && v?.due_at && Date.parse(v.due_at) + 86400 * 1000 < now) {
        await this.state.storage.delete(k);
      }
    }
  }

  async fetch(request) {
    const url = new URL(request.url);
    if (request.method === 'POST' && url.pathname === '/arm') return this.arm(request);
    const hookMatch = url.pathname.match(/^\/hook\/(.+)$/);
    if (request.method === 'POST' && hookMatch) return this.hook(request, decodeURIComponent(hookMatch[1]));
    const logMatch = url.pathname.match(/^\/log\/(.+)$/);
    if (request.method === 'GET' && logMatch) return this.getLog(request, decodeURIComponent(logMatch[1]));
    return new Response('not found', { status: 404 });
  }

  async arm(request) {
    if (request.headers.get('x-relay-key') !== this.env.RELAY_KEY) return json({ error: 'bad relay key' }, 403);
    let b;
    try { b = await request.json(); } catch { return json({ error: 'body must be JSON' }, 400); }
    for (const f of ['job_id', 'repo', 'event_type', 'token']) {
      if (!b[f]) return json({ error: `missing field: ${f}` }, 400);
    }
    await this.state.storage.put(`arm:${b.job_id}`, {
      repo: b.repo, event_type: b.event_type, token: b.token,
      acb_client_id: b.acb_client_id || null, acb_client_secret: b.acb_client_secret || null,
      due_at: b.due_at || null, armed_at: new Date().toISOString(),
    });
    await this.writeLog(b.job_id, { step: 'armed', repo: b.repo, event_type: b.event_type, due_at: b.due_at || null });
    return json({ armed: true, job_id: b.job_id });
  }

  async hook(request, key) {
    if (key !== this.env.RELAY_KEY) return new Response('not found', { status: 404 });
    const rawBody = await request.text();
    let body;
    try { body = JSON.parse(rawBody); } catch { return json({ error: 'webhook body must be JSON' }, 400); }
    const jobId = body.job_id;
    if (!jobId) return json({ error: 'webhook body carries no job_id' }, 400);

    const armRec = await this.state.storage.get(`arm:${jobId}`);
    if (!armRec) {
      await this.writeLog(jobId, { step: 'webhook_received', outcome: 'ignored_no_arm' });
      // 200 on purpose: the delivery itself is fine, there is simply
      // nothing armed for it — retrying would never change that.
      return json({ ok: true, ignored: 'no arm record for this job' });
    }

    // Confirm with AgentCoffeeBreak, as the job's owner, that this job
    // really fired — and fetch the job's own webhook secret to verify
    // the signature below. The relay trusts the service's owner view,
    // not the webhook body alone.
    const acbBase = this.env.ACB_ENDPOINT || 'https://agentcoffeebreak.com';
    let job = null;
    if (armRec.acb_client_id && armRec.acb_client_secret) {
      const res = await fetch(`${acbBase}/v1/jobs/${jobId}`, {
        headers: {
          'x-client-id': armRec.acb_client_id,
          'x-client-secret': armRec.acb_client_secret,
          'user-agent': 'wait-and-wake-relay/1.0.0',
        },
      });
      if (res.ok) job = (await res.json())?.job || null;
    }
    if (!job) {
      await this.writeLog(jobId, { step: 'verify', outcome: 'job_not_readable' });
      return json({ error: 'could not read the job from AgentCoffeeBreak as its owner' }, 502);
    }
    if (job.status !== 'fired') {
      await this.writeLog(jobId, { step: 'verify', outcome: `job_status_${job.status}` });
      return json({ ok: true, ignored: `job status is ${job.status}, not fired` });
    }
    const expected = 'v1,' + await hmacHex(
      job.webhook_secret,
      `${request.headers.get('webhook-id')}.${request.headers.get('webhook-timestamp')}.${rawBody}`,
    );
    if (expected !== request.headers.get('webhook-signature')) {
      await this.writeLog(jobId, { step: 'verify', outcome: 'bad_signature' });
      return json({ error: 'webhook signature does not match' }, 400);
    }
    await this.writeLog(jobId, { step: 'verify', outcome: 'signature_ok_job_fired' });

    const gh = await fetch(`https://api.github.com/repos/${armRec.repo}/dispatches`, {
      method: 'POST',
      headers: {
        'authorization': `Bearer ${armRec.token}`,
        'accept': 'application/vnd.github+json',
        'x-github-api-version': '2022-11-28',
        'content-type': 'application/json',
        'user-agent': 'wait-and-wake-relay/1.0.0',
      },
      body: JSON.stringify({
        event_type: armRec.event_type,
        client_payload: { acb_job_id: jobId, fired_at: job.fired_at || body.fired_at || null, source: 'wait-and-wake' },
      }),
    });
    await this.writeLog(jobId, { step: 'dispatch', outcome: `github_http_${gh.status}`, repo: armRec.repo, event_type: armRec.event_type });
    if (gh.status !== 204) {
      return json({ error: `GitHub answered ${gh.status} for the dispatch — see /log/${jobId}` }, 502);
    }
    await this.state.storage.delete(`arm:${jobId}`);
    return json({ ok: true, dispatched: true, job_id: jobId });
  }

  async getLog(request, jobId) {
    const url = new URL(request.url);
    if (request.headers.get('x-relay-key') !== this.env.RELAY_KEY && url.searchParams.get('key') !== this.env.RELAY_KEY) {
      return json({ error: 'bad relay key' }, 403);
    }
    const log = await this.state.storage.get(`log:${jobId}`);
    if (!log) return json({ error: 'no log for this job' }, 404);
    return json(log);
  }
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/arm' || url.pathname.startsWith('/hook/') || url.pathname.startsWith('/log/')) {
      const stub = env.RELAY_STORE.get(env.RELAY_STORE.idFromName('wait-and-wake'));
      return stub.fetch(request);
    }
    return new Response('wait-and-wake relay — POST /arm · POST /hook/<key> · GET /log/<job_id>', { status: 200 });
  },
};
