// Cloudflare Worker: anonymous, opt-in Cyanide compatibility collector.
//
// Privacy & abuse properties:
// - Strict allowlist of 11 short fields; unknown fields or oversized bodies rejected.
// - NO GitHub token needed (uses Cloudflare KV only). No secrets in the IPA.
// - Client IP is never stored in aggregate data; rate-limit keys store a salted
//   SHA-256 prefix with a 2-hour KV TTL and are excluded from /summary.

const ALLOWED_KEYS = [
  'v', 'app', 'app_build', 'machine', 'board', 'ios', 'build',
  'kernel_sha256', 'tier', 'outcome', 'ts',
].sort();
const ALLOWED_KEY_SET = new Set(ALLOWED_KEYS);
const TIERS = new Set(['supported', 'experimental', 'beta_files']);
const OUTCOMES = new Set(['krw_verified']);
const MAX_BODY = 4096;
const MAX_PER_HOUR_PER_IP = 12;
const AGG_PREFIX = 'agg:v1:';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

function isStr(v, min, max) {
  return typeof v === 'string' && v.length >= min && v.length <= max;
}

export function validateReport(obj) {
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return 'body must be a JSON object';
  for (const k of Object.keys(obj)) {
    if (!ALLOWED_KEY_SET.has(k)) return `unknown field: ${k}`;
  }
  for (const k of ALLOWED_KEY_SET) {
    if (!(k in obj)) return `missing field: ${k}`;
  }
  if (obj.v !== 1) return 'v must be 1';
  if (!isStr(obj.app, 3, 16) || !/^\d{1,3}\.\d{1,3}(\.\d{1,3})?$/.test(obj.app)) return 'bad app';
  if (!isStr(obj.app_build, 1, 12) || !/^\d{1,12}$/.test(obj.app_build)) return 'bad app_build';
  if (!isStr(obj.machine, 6, 12) || !/^(iPhone|iPad)\d{1,2},\d{1,2}$/.test(obj.machine)) return 'bad machine';
  if (!isStr(obj.board, 3, 8) || !/^[A-Za-z0-9]{3,8}$/.test(obj.board)) return 'bad board';
  if (!isStr(obj.ios, 4, 8) || !/^27\.[0-2](\.\d{1,2})?$/.test(obj.ios)) return 'bad ios';
  if (!isStr(obj.build, 6, 8) || !/^24[AB][0-9A-Za-z]{3,5}$/.test(obj.build)) return 'bad build';
  if (!isStr(obj.kernel_sha256, 0, 64) || !(obj.kernel_sha256 === '' || /^[0-9a-f]{64}$/.test(obj.kernel_sha256))) return 'bad kernel_sha256';
  if (!TIERS.has(obj.tier)) return 'bad tier';
  if (!OUTCOMES.has(obj.outcome)) return 'bad outcome';
  if (!isStr(obj.ts, 10, 10) || !/^\d{4}-\d{2}-\d{2}$/.test(obj.ts) || Number.isNaN(Date.parse(obj.ts))) return 'bad ts';
  return null;
}

async function ipHash(request, env) {
  const ip = request.headers.get('CF-Connecting-IP') || request.headers.get('x-forwarded-for') || 'unknown';
  const salt = (env && env.RATE_SALT) || 'cyanide-compat-rate-v1';
  const data = new TextEncoder().encode(`${salt}:${ip}`);
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest)).slice(0, 12).map(b => b.toString(16).padStart(2, '0')).join('');
}

function jsonResponse(body, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS, ...extraHeaders },
  });
}

export async function handleFetch(request, env) {
  const kv = env && env.COMPAT_KV;
  const url = new URL(request.url);
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (url.pathname === '/' && request.method === 'GET') {
    return jsonResponse({ ok: true, service: 'cyanide-compat-telemetry', schema: 1 });
  }
  if (!kv) return jsonResponse({ error: 'kv_not_configured' }, 503);

  if (url.pathname === '/report' && request.method === 'POST') {
    const ctype = (request.headers.get('content-type') || '').toLowerCase();
    if (!ctype.includes('application/json')) return jsonResponse({ error: 'content_type_must_be_json' }, 415);
    const raw = await request.text();
    if (raw.length > MAX_BODY) return jsonResponse({ error: 'body_too_large' }, 413);
    let obj = null;
    try { obj = JSON.parse(raw); } catch (_) { return jsonResponse({ error: 'invalid_json' }, 400); }
    const err = validateReport(obj);
    if (err) return jsonResponse({ error: err }, 400);

    // Rate limit per salted IP hash + UTC hour (TTL 2h, never exported).
    const hourKey = new Date().toISOString().slice(0, 13);
    const h = await ipHash(request, env);
    const rlKey = `rl:${h}:${hourKey}`;
    const cur = Number((await kv.get(rlKey)) || '0');
    if (cur >= MAX_PER_HOUR_PER_IP) return jsonResponse({ error: 'rate_limited' }, 429);
    await kv.put(rlKey, String(cur + 1), { expirationTtl: 7200 });

    const today = new Date().toISOString().slice(0, 10);
    const aggKey = `${AGG_PREFIX}${obj.machine}:${obj.build}:${obj.tier}:${obj.outcome}`;
    const existing = (await kv.get(aggKey, { type: 'json' })) || null;
    const appKey = `${obj.app} (${obj.app_build})`;
    const apps = (existing && existing.apps && typeof existing.apps === 'object') ? { ...existing.apps } : {};
    apps[appKey] = (apps[appKey] || 0) + 1;
    // Bound distinct app labels per entry to keep KV values small.
    const appKeys = Object.keys(apps);
    if (appKeys.length > 12) {
      appKeys.sort((a, b) => apps[b] - apps[a]);
      for (const k of appKeys.slice(12)) delete apps[k];
    }
    const entry = {
      machine: obj.machine,
      build: obj.build,
      tier: obj.tier,
      outcome: obj.outcome,
      count: (existing && Number.isInteger(existing.count) ? existing.count : 0) + 1,
      first_seen: existing && existing.first_seen ? existing.first_seen : today,
      last_seen: today,
      apps,
    };
    await kv.put(aggKey, JSON.stringify(entry));
    return jsonResponse({ ok: true, recorded: 1 });
  }

  if (url.pathname === '/summary' && request.method === 'GET') {
    const entries = [];
    let cursor = undefined;
    let pages = 0;
    do {
      const page = await kv.list({ prefix: AGG_PREFIX, limit: 1000, cursor });
      for (const k of page.keys) {
        if (!k.name.startsWith(AGG_PREFIX)) continue;
        const val = await kv.get(k.name, { type: 'json' });
        if (val && val.machine && val.build) entries.push(val);
      }
      cursor = page.list_complete ? undefined : page.cursor;
      pages++;
    } while (cursor && pages < 20);
    entries.sort((a, b) =>
      a.machine.localeCompare(b.machine) || a.build.localeCompare(b.build) || a.tier.localeCompare(b.tier));
    return jsonResponse(
      { schema: 1, generated_at: new Date().toISOString(), entries },
      200,
      { 'Cache-Control': 'public, max-age=300' },
    );
  }

  return jsonResponse({ error: 'not_found' }, 404);
}

export default {
  async fetch(request, env, ctx) {
    return handleFetch(request, env);
  },
};
