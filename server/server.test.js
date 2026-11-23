'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { createApp } = require('./server');
const { Store } = require('./store');

async function setup() {
  let t = 1_000_000;
  const clock = { advance: (ms) => { t += ms; }, now: () => t };
  const { server } = createApp({
    store: new Store(null), secret: Buffer.alloc(32, 7), now: clock.now,
    corsOrigins: ['https://bird.example'],
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}`;
  const call = async (method, path, { body, token, headers } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: { ...(body ? { 'content-type': 'application/json' } : {}), ...(token ? { authorization: `Bearer ${token}` } : {}), ...headers },
      body: body === undefined ? undefined : typeof body === 'string' ? body : JSON.stringify(body),
    });
    return { status: res.status, json: await res.json().catch(() => null), headers: res.headers };
  };
  const register = async (name) => (await call('POST', '/v1/players', { body: { name } })).json;
  return { clock, call, register, close: () => server.close() };
}

async function play(env, token, score, flaps, ms) {
  const { json: { run } } = await env.call('POST', '/v1/runs', { token });
  env.clock.advance(ms);
  return env.call('POST', '/v1/runs/finish', { token, body: { run, score, flaps } });
}

test('register, play, appear on leaderboard', async () => {
  const env = await setup();
  const me = await env.register('Alice');
  assert.match(me.token, /^[0-9a-f]{32}\.[A-Za-z0-9_-]{43}$/);
  const r = await play(env, me.token, 10, 30, 20_000);
  assert.equal(r.status, 200);
  assert.deepEqual([r.json.best, r.json.newBest, r.json.rank], [10, true, 1]);
  const lb = await env.call('GET', '/v1/leaderboard', { token: me.token });
  assert.deepEqual(lb.json.top, [{ rank: 1, name: 'Alice', score: 10 }]);
  assert.equal(lb.json.me.rank, 1);
  // secrets/ids never leak in the public listing
  assert.ok(!JSON.stringify(lb.json).includes(me.playerId));
  env.close();
});

test('lower score does not replace best; ties rank earliest first', async () => {
  const env = await setup();
  const a = await env.register('Ann'), b = await env.register('Bob');
  await play(env, a.token, 8, 20, 15_000);
  await play(env, b.token, 8, 20, 15_000);
  const low = await play(env, a.token, 3, 10, 6_000);
  assert.equal(low.json.best, 8);
  assert.equal(low.json.newBest, false);
  const lb = await env.call('GET', '/v1/leaderboard');
  assert.deepEqual(lb.json.top.map((x) => x.name), ['Ann', 'Bob']);
  env.close();
});

test('names: validation, uniqueness (case-insensitive), no HTML', async () => {
  const env = await setup();
  assert.equal((await env.call('POST', '/v1/players', { body: { name: '<script>' } })).status, 400);
  assert.equal((await env.call('POST', '/v1/players', { body: { name: 'ab' } })).status, 400);
  assert.equal((await env.call('POST', '/v1/players', { body: { name: 123 } })).status, 400);
  assert.equal((await env.call('POST', '/v1/players', { body: { name: 'Zed' } })).status, 201);
  assert.equal((await env.call('POST', '/v1/players', { body: { name: 'zED' } })).status, 409);
  env.close();
});

test('auth: missing/forged/wrong-secret credentials are rejected', async () => {
  const env = await setup();
  const me = await env.register('Carol');
  assert.equal((await env.call('POST', '/v1/runs')).status, 401);
  assert.equal((await env.call('POST', '/v1/runs', { token: `${me.playerId}.${'A'.repeat(43)}` })).status, 401);
  assert.equal((await env.call('POST', '/v1/runs', { token: `${'0'.repeat(32)}.${me.secret}` })).status, 401);
  env.close();
});

test('cheats: impossible score for elapsed time, replay, tampered token, other player\'s run', async () => {
  const env = await setup();
  const a = await env.register('Dan'), b = await env.register('Eve');

  // 500 pipes in 5 seconds is faster than the physics allow.
  assert.equal((await play(env, a.token, 500, 100, 5_000)).status, 422);
  // instant score
  assert.equal((await play(env, a.token, 1, 1, 100)).status, 422);
  // inflated flaps
  assert.equal((await play(env, a.token, 5, 5000, 10_000)).status, 422);
  // score 0 with no flaps is fine (die immediately) and harmless
  assert.equal((await play(env, a.token, 0, 0, 2_000)).status, 200);

  // replay of a spent run
  const { json: { run } } = await env.call('POST', '/v1/runs', { token: a.token });
  env.clock.advance(10_000);
  const body = { run, score: 5, flaps: 15 };
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: a.token, body })).status, 200);
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: a.token, body })).status, 409);

  // tampered token (flip start time)
  const r2 = (await env.call('POST', '/v1/runs', { token: a.token })).json.run;
  const forged = Buffer.from(JSON.stringify({ ...JSON.parse(Buffer.from(r2.split('.')[0], 'base64url')), iat: 1 })).toString('base64url') + '.' + r2.split('.')[1];
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: a.token, body: { run: forged, score: 100, flaps: 300 } })).status, 401);

  // someone else's run token
  const r3 = (await env.call('POST', '/v1/runs', { token: a.token })).json.run;
  env.clock.advance(10_000);
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: b.token, body: { run: r3, score: 5, flaps: 15 } })).status, 403);

  // expired run (>30 min)
  const r4 = (await env.call('POST', '/v1/runs', { token: a.token })).json.run;
  env.clock.advance(31 * 60 * 1000);
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: a.token, body: { run: r4, score: 5, flaps: 15 } })).status, 400);

  // bad types
  const r5 = (await env.call('POST', '/v1/runs', { token: a.token })).json.run;
  env.clock.advance(10_000);
  for (const bad of [{ score: -1, flaps: 1 }, { score: 1.5, flaps: 1 }, { score: '9', flaps: 1 }, { score: 1e9, flaps: 1 }]) {
    assert.equal((await env.call('POST', '/v1/runs/finish', { token: a.token, body: { run: r5, ...bad } })).status, 400);
  }
  env.close();
});

test('input hardening: content-type, size, malformed json, unknown route', async () => {
  const env = await setup();
  assert.equal((await env.call('POST', '/v1/players', { body: 'name=x', headers: { 'content-type': 'text/plain' } })).status, 415);
  assert.equal((await env.call('POST', '/v1/players', { body: '{not json' })).status, 400);
  assert.equal((await env.call('POST', '/v1/players', { body: { name: 'x'.repeat(5000) } })).status, 413);
  assert.equal((await env.call('GET', '/v1/nope')).status, 404);
  env.close();
});

test('rate limits: registration per IP', async () => {
  const env = await setup();
  const codes = [];
  for (let i = 0; i < 7; i++) codes.push((await env.call('POST', '/v1/players', { body: { name: `Player${i}` } })).status);
  assert.deepEqual(codes, [201, 201, 201, 201, 201, 429, 429]);
  env.close();
});

test('CORS: only allow-listed origins; security headers present', async () => {
  const env = await setup();
  const ok = await env.call('GET', '/healthz', { headers: { origin: 'https://bird.example' } });
  assert.equal(ok.headers.get('access-control-allow-origin'), 'https://bird.example');
  const bad = await env.call('GET', '/healthz', { headers: { origin: 'https://evil.example' } });
  assert.equal(bad.headers.get('access-control-allow-origin'), null);
  assert.equal(ok.headers.get('x-content-type-options'), 'nosniff');
  assert.equal(ok.headers.get('x-powered-by'), null);
  env.close();
});

test('rename keeps score and enforces uniqueness', async () => {
  const env = await setup();
  const a = await env.register('Finn'); await env.register('Gus');
  await play(env, a.token, 4, 12, 8_000);
  assert.equal((await env.call('PATCH', '/v1/players/me', { token: a.token, body: { name: 'gus' } })).status, 409);
  const r = await env.call('PATCH', '/v1/players/me', { token: a.token, body: { name: 'Finn II' } });
  assert.deepEqual([r.status, r.json.best], [200, 4]);
  env.close();
});

// ---- Kill switch (LaunchDarkly server SDK, using the SDK's offline TestData source) ----
async function setupWithLD() {
  const LD = require('@launchdarkly/node-server-sdk');
  const td = new LD.integrations.TestData();
  td.update(td.flag('leaderboard-killswitch').booleanFlag().variationForAll(false));
  const ld = LD.init('sdk-test', { updateProcessor: td.getFactory(), sendEvents: false, logger: LD.basicLogger({ level: 'none' }) });
  await ld.waitForInitialization({ timeout: 5 });
  let t = 1_000_000;
  const { server } = createApp({ store: new Store(null), secret: Buffer.alloc(32, 7), now: () => t, ld });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}`;
  const call = async (method, path, { body, token } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: { ...(body ? { 'content-type': 'application/json' } : {}), ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, json: await res.json().catch(() => null), headers: res.headers };
  };
  const kill = (on) => td.update(td.flag('leaderboard-killswitch').booleanFlag().variationForAll(on));
  return { call, kill, advance: (ms) => { t += ms; }, close: () => { server.close(); ld.close(); } };
}

test('killswitch: a client that IGNORES the flag gets a clean 503 on every /v1 route', async () => {
  const env = await setupWithLD();
  const me = (await env.call('POST', '/v1/players', { body: { name: 'Hank' } })).json;
  const run = (await env.call('POST', '/v1/runs', { token: me.token })).json.run; // started while ON
  env.advance(10_000);

  await env.kill(true); // ops flips the kill switch in LaunchDarkly

  // The "misbehaving client" keeps hammering the API as if the flag didn't exist.
  const attempts = [
    env.call('GET', '/v1/leaderboard'),
    env.call('POST', '/v1/players', { body: { name: 'Ivy' } }),
    env.call('POST', '/v1/runs', { token: me.token }),
    env.call('POST', '/v1/runs/finish', { token: me.token, body: { run, score: 5, flaps: 15 } }),
  ];
  for (const r of await Promise.all(attempts)) {
    assert.equal(r.status, 503);
    assert.equal(r.json.error, 'leaderboard_disabled');
    assert.equal(r.headers.get('retry-after'), '30');
  }
  // Health checks still work so the platform doesn't restart the server.
  assert.equal((await env.call('GET', '/healthz')).status, 200);

  // The score submitted while killed was NOT recorded; turning the switch off restores service
  // and the (still unspent) run token is accepted.
  await env.kill(false);
  assert.equal((await env.call('GET', '/v1/leaderboard')).json.total, 0);
  assert.equal((await env.call('POST', '/v1/runs/finish', { token: me.token, body: { run, score: 5, flaps: 15 } })).status, 200);
  env.close();
});

test('ranking cache refreshes after scores and renames', async () => {
  const env = await setup();
  const a = await env.register('Kay'), b = await env.register('Lou');
  await play(env, a.token, 3, 10, 6_000);
  assert.deepEqual((await env.call('GET', '/v1/leaderboard')).json.top.map((x) => x.name), ['Kay']);
  await play(env, b.token, 9, 25, 16_000);
  assert.deepEqual((await env.call('GET', '/v1/leaderboard')).json.top.map((x) => x.name), ['Lou', 'Kay']);
  await env.call('PATCH', '/v1/players/me', { token: b.token, body: { name: 'Louise' } });
  assert.equal((await env.call('GET', '/v1/leaderboard')).json.top[0].name, 'Louise');
  env.close();
});
