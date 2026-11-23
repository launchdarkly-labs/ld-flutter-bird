'use strict';
/**
 * Flappy LD leaderboard server. Zero dependencies (Node >= 18) except the LaunchDarkly server SDK.
 *
 * Trust model: the game runs on the client, so a score can never be *proven*.
 * What this server does is make cheating expensive and impersonation impossible:
 *
 *  - Players register a unique name and get a random secret (stored only as a
 *    SHA-256 hash). Every score submission is authenticated with it, so nobody
 *    can post scores under someone else's name.
 *  - A run must be *started* on the server first. The server hands back an
 *    HMAC-signed, single-use token carrying the server's own start time, so
 *    the client can't forge or replay runs, or claim an arbitrary duration.
 *  - On finish, the claimed score is checked against server-measured elapsed
 *    time (pipes are 250px apart and the game speed is bounded) and flap count.
 *  - Kill switch: the `leaderboard-killswitch` LaunchDarkly flag (true = off) is
 *    evaluated here on every /v1 request. The app checks it too, but the server
 *    never relies on that: a client that ignores the flag just gets a clean 503.
 *  - Strict input validation, body-size cap, per-IP / per-player rate limits,
 *    CORS allow-list, security headers, constant-time secret comparison.
 */
const http = require('node:http');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const LD = require('@launchdarkly/node-server-sdk');
const { Store } = require('./store');

const KILLSWITCH_FLAG = 'leaderboard-killswitch';

// ---- Config (env) ----
const cfg = {
  port: int(process.env.PORT, 8787),
  host: process.env.HOST || '127.0.0.1',
  dataFile: process.env.DATA_FILE || path.join(__dirname, 'data', 'leaderboard.json'),
  // Comma-separated allowed browser origins for CORS. Native apps ignore CORS.
  corsOrigins: (process.env.CORS_ORIGINS || '').split(',').map((s) => s.trim()).filter(Boolean),
  // Only enable behind a proxy you control (e.g. Cloudflare); lets us read the real client IP.
  trustProxy: process.env.TRUST_PROXY === '1',
  // Game-physics bounds used for plausibility checks.
  pipeSpacing: 250,        // px between pipes (game_screen.dart)
  maxSpeed: num(process.env.MAX_GAME_SPEED, 400), // px/s; flag default is 170
  maxScore: int(process.env.MAX_SCORE, 5000),
  maxSessionMs: 30 * 60 * 1000,
  minSessionMs: 800,
  maxPlayers: int(process.env.MAX_PLAYERS, 20000),
};
function int(v, d) { const n = Number.parseInt(v, 10); return Number.isFinite(n) ? n : d; }
function num(v, d) { const n = Number(v); return Number.isFinite(n) && n > 0 ? n : d; }

/** HMAC key for session tokens. From env, else generated once and persisted (0600). */
function loadSecret(dataFile) {
  if (process.env.SERVER_SECRET) {
    if (process.env.SERVER_SECRET.length < 32) throw new Error('SERVER_SECRET must be >= 32 chars');
    return Buffer.from(process.env.SERVER_SECRET);
  }
  const f = path.join(path.dirname(dataFile), '.server_secret');
  try { return Buffer.from(fs.readFileSync(f, 'utf8').trim(), 'hex'); } catch { /* generate */ }
  const s = crypto.randomBytes(32);
  fs.mkdirSync(path.dirname(f), { recursive: true });
  fs.writeFileSync(f, s.toString('hex'), { mode: 0o600 });
  return s;
}

// ---- Small helpers ----
const b64u = (buf) => Buffer.from(buf).toString('base64url');
const sha256 = (s) => crypto.createHash('sha256').update(s).digest();
const safeEq = (a, b) => a.length === b.length && crypto.timingSafeEqual(a, b);

class HttpError extends Error {
  constructor(status, code) { super(code); this.status = status; this.code = code; }
}

/** Fixed-window rate limiter keyed by string. */
class RateLimiter {
  constructor() { this.hits = new Map(); }
  /** Throws 429 if `key` exceeded `limit` hits within `windowMs`. */
  hit(key, limit, windowMs, now = Date.now()) {
    const e = this.hits.get(key);
    if (!e || e.reset <= now) { this.hits.set(key, { n: 1, reset: now + windowMs }); return; }
    if (++e.n > limit) throw new HttpError(429, 'rate_limited');
  }
  sweep(now = Date.now()) { for (const [k, e] of this.hits) if (e.reset <= now) this.hits.delete(k); }
}

const NAME_RE = /^[A-Za-z0-9][A-Za-z0-9 _-]{1,14}[A-Za-z0-9]$/; // 3-16 chars, no leading/trailing space/punct
function validName(raw) {
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_name');
  const name = raw.normalize('NFKC').trim().replace(/\s+/g, ' ');
  if (!NAME_RE.test(name)) throw new HttpError(400, 'invalid_name');
  return { name, key: name.toLowerCase() };
}

function createApp(opts = {}) {
  const config = { ...cfg, ...opts };
  const store = opts.store || new Store(config.dataFile);
  const secret = opts.secret || loadSecret(config.dataFile);
  const limiter = new RateLimiter();
  const now = opts.now || (() => Date.now());

  // ---- LaunchDarkly (server-side SDK). `opts.ld` lets tests inject a client. ----
  let ld = opts.ld || null;
  if (!ld && process.env.LD_SDK_KEY) {
    ld = LD.init(process.env.LD_SDK_KEY);
    ld.waitForInitialization({ timeout: 5 }).catch((e) => console.warn('LD init:', e.message));
  }
  // Fails open (not killed) if LD is unreachable/unconfigured; set KILLSWITCH=1 to force it on locally.
  async function isKilled(req) {
    if (process.env.KILLSWITCH === '1') return true;
    if (!ld) return false;
    // Context only picks flag targeting (e.g. kill for one player); auth is still enforced by the route.
    const m = /^Bearer ([0-9a-f]{32})\./.exec(req.headers.authorization || '');
    const context = m ? { kind: 'user', key: m[1] } : { kind: 'user', key: 'anonymous', anonymous: true };
    try { return (await ld.variation(KILLSWITCH_FLAG, context, false)) === true; }
    catch { return false; }
  }

  // ---- Session tokens: base64url(payload).base64url(hmac) ----
  const sign = (payload) => {
    const body = b64u(JSON.stringify(payload));
    return `${body}.${b64u(crypto.createHmac('sha256', secret).update(body).digest())}`;
  };
  const verify = (token) => {
    if (typeof token !== 'string' || token.length > 512) throw new HttpError(401, 'bad_token');
    const [body, mac, extra] = token.split('.');
    if (!body || !mac || extra !== undefined) throw new HttpError(401, 'bad_token');
    const want = crypto.createHmac('sha256', secret).update(body).digest();
    if (!safeEq(Buffer.from(mac, 'base64url'), want)) throw new HttpError(401, 'bad_token');
    try { return JSON.parse(Buffer.from(body, 'base64url').toString('utf8')); }
    catch { throw new HttpError(401, 'bad_token'); }
  };

  // ---- Auth: "Authorization: Bearer <playerId>.<secret>" ----
  function authPlayer(req) {
    const h = req.headers.authorization || '';
    const m = /^Bearer ([0-9a-f]{32})\.([A-Za-z0-9_-]{43})$/.exec(h);
    if (!m) throw new HttpError(401, 'unauthorized');
    const player = store.getPlayer(m[1]);
    // Compare against a dummy hash when the player is unknown so timing is uniform.
    const stored = player ? Buffer.from(player.secretHash, 'hex') : Buffer.alloc(32);
    const ok = safeEq(sha256(m[2]), stored) && player;
    if (!ok) throw new HttpError(401, 'unauthorized');
    return { id: m[1], player };
  }

  function clientIp(req) {
    if (config.trustProxy) {
      const cf = req.headers['cf-connecting-ip'];
      if (typeof cf === 'string' && cf) return cf;
      const xff = req.headers['x-forwarded-for'];
      if (typeof xff === 'string' && xff) return xff.split(',').pop().trim();
    }
    return req.socket.remoteAddress || 'unknown';
  }

  async function readJson(req) {
    const ct = (req.headers['content-type'] || '').split(';')[0].trim();
    if (ct !== 'application/json') throw new HttpError(415, 'json_required');
    const chunks = [];
    let size = 0;
    for await (const c of req) {
      size += c.length;
      if (size > 2048) throw new HttpError(413, 'too_large');
      chunks.push(c);
    }
    try {
      const v = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (v === null || typeof v !== 'object' || Array.isArray(v)) throw 0;
      return v;
    } catch { throw new HttpError(400, 'bad_json'); }
  }

  const isUint = (v, max) => Number.isInteger(v) && v >= 0 && v <= max;

  // ---- Routes ----
  const routes = {
    'GET /healthz': async () => ({ ok: true }),

    // Public: top N + (if authenticated) the caller's own rank.
    'GET /v1/leaderboard': async (req, url) => {
      const limit = Math.min(Math.max(int(url.searchParams.get('limit'), 10), 1), 100);
      const ranked = store.ranked();
      const out = { top: ranked.slice(0, limit).map(({ rank, name, score }) => ({ rank, name, score })), total: ranked.length };
      if (req.headers.authorization) {
        const { id, player } = authPlayer(req);
        const mine = ranked.find((r) => r.id === id);
        out.me = { name: player.name, best: player.best, rank: mine ? mine.rank : null };
      }
      return out;
    },

    // Claim a name. Returns the secret exactly once.
    'POST /v1/players': async (req) => {
      limiter.hit(`reg:${clientIp(req)}`, 5, 60 * 60 * 1000, now());
      const body = await readJson(req);
      const { name, key } = validName(body.name);
      if (store.playerCount >= config.maxPlayers) throw new HttpError(503, 'full');
      if (store.idForName(key)) throw new HttpError(409, 'name_taken');
      const id = crypto.randomBytes(16).toString('hex');
      const secretStr = crypto.randomBytes(32).toString('base64url'); // 43 chars
      store.addPlayer(id, {
        name, nameKey: key, secretHash: sha256(secretStr).toString('hex'),
        created: now(), best: 0, bestAt: 0, runs: 0,
      });
      return { status: 201, body: { playerId: id, secret: secretStr, name, token: `${id}.${secretStr}` } };
    },

    'PATCH /v1/players/me': async (req) => {
      const { id, player } = authPlayer(req);
      limiter.hit(`rename:${id}`, 5, 60 * 60 * 1000, now());
      const { name, key } = validName((await readJson(req)).name);
      const owner = store.idForName(key);
      if (owner && owner !== id) throw new HttpError(409, 'name_taken');
      store.rename(id, name, key);
      return { name, best: player.best };
    },

    // Step 1: server notes the start time and returns a signed single-use run token.
    'POST /v1/runs': async (req) => {
      const { id } = authPlayer(req);
      limiter.hit(`run:${id}`, 60, 60 * 1000, now());
      limiter.hit(`runip:${clientIp(req)}`, 120, 60 * 1000, now());
      const iat = now();
      const sid = crypto.randomBytes(12).toString('hex');
      return { status: 201, body: { run: sign({ sid, pid: id, iat }) } };
    },

    // Step 2: submit the result. Score is validated against server-measured time.
    'POST /v1/runs/finish': async (req) => {
      const { id, player } = authPlayer(req);
      limiter.hit(`fin:${id}`, 60, 60 * 1000, now());
      const body = await readJson(req);
      const claim = verify(body.run);
      if (claim.pid !== id) throw new HttpError(403, 'run_not_yours');
      const t = now();
      const elapsed = t - claim.iat;
      if (!(elapsed >= 0) || elapsed > config.maxSessionMs) throw new HttpError(400, 'run_expired');
      if (!isUint(body.score, config.maxScore) || !isUint(body.flaps, 100000)) throw new HttpError(400, 'invalid_result');
      const { score, flaps } = body;

      // Plausibility: reaching `score` means clearing (score-1) pipe gaps, each 250px apart,
      // at no more than maxSpeed px/s. Humans also can't tap faster than ~15/s, and the bird
      // can't stay airborne without flapping.
      const secs = elapsed / 1000;
      const minSecs = score > 1 ? ((score - 1) * config.pipeSpacing) / config.maxSpeed : 0;
      const reject = (why) => {
        console.warn(JSON.stringify({ ev: 'reject', why, pid: id, score, flaps, elapsedMs: elapsed }));
        throw new HttpError(422, 'implausible_result');
      };
      if (score > 0 && elapsed < config.minSessionMs) reject('too_fast');
      if (secs < minSecs) reject('score_faster_than_physics');
      if (flaps > secs * 15 + 5) reject('too_many_flaps');
      if (score > 0 && flaps * 10 < secs - 10) reject('too_few_flaps');
      if (score > 0 && flaps < 1) reject('no_flaps');

      // Only now burn the token (so a rejected/typo'd submit doesn't waste a legit run).
      if (!store.spend(claim.sid, claim.iat + config.maxSessionMs)) throw new HttpError(409, 'run_already_used');
      player.runs++;
      const newBest = score > player.best;
      if (newBest) { player.best = score; player.bestAt = t; }
      store.save();
      const ranked = store.ranked();
      const mine = ranked.find((r) => r.id === id);
      return { accepted: true, score, best: player.best, newBest, rank: mine ? mine.rank : null };
    },
  };

  // ---- HTTP plumbing ----
  async function handle(req, res) {
    const origin = req.headers.origin;
    const url = new URL(req.url, 'http://x');
    // Security headers on every response.
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Content-Security-Policy', "default-src 'none'; frame-ancestors 'none'");
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.setHeader('Strict-Transport-Security', 'max-age=31536000');
    if (origin && config.corsOrigins.includes(origin)) {
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Vary', 'Origin');
      res.setHeader('Access-Control-Allow-Headers', 'Authorization, Content-Type');
      res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PATCH, OPTIONS');
      res.setHeader('Access-Control-Max-Age', '600');
    }
    const send = (status, body) => {
      const s = JSON.stringify(body);
      res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(s) });
      res.end(s);
    };
    try {
      if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }
      limiter.hit(`ip:${clientIp(req)}`, 300, 60 * 1000, now());
      const route = routes[`${req.method} ${url.pathname}`];
      if (!route) throw new HttpError(404, 'not_found');
      if (url.pathname.startsWith('/v1/') && (await isKilled(req))) {
        console.warn(JSON.stringify({ ev: 'killswitch', method: req.method, path: url.pathname }));
        res.setHeader('Retry-After', '30');
        return send(503, { error: 'leaderboard_disabled', message: 'Leaderboard is temporarily disabled. Try again later.', retryAfter: 30 });
      }
      const r = await route(req, url);
      if (r && r.status && r.body) send(r.status, r.body); else send(200, r);
    } catch (e) {
      if (e instanceof HttpError) {
        if (e.status === 429) res.setHeader('Retry-After', '60');
        return send(e.status, { error: e.code });
      }
      console.error('unhandled', e); // never leak internals to the client
      send(500, { error: 'server_error' });
    }
  }

  const server = http.createServer(handle);
  server.requestTimeout = 10_000;
  server.headersTimeout = 5_000;
  server.maxHeadersCount = 50;
  server.maxRequestsPerSocket = 100;

  const housekeeping = setInterval(() => { limiter.sweep(now()); store.prune(now()); }, 60_000);
  housekeeping.unref();
  server.on('close', () => { clearInterval(housekeeping); store.flush(); if (!opts.ld && ld) ld.close(); });

  return { server, store };
}

if (require.main === module) {
  const { server, store } = createApp();
  server.listen(cfg.port, cfg.host, () => console.log(`leaderboard listening on http://${cfg.host}:${cfg.port}`));
  const stop = () => { server.close(); store.flush(); process.exit(0); };
  process.on('SIGINT', stop);
  process.on('SIGTERM', stop);
}

module.exports = { createApp };
