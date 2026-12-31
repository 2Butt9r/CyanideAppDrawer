// Cloudflare Worker: Cyanide compatibility collector (schema 2).
//
// Security & privacy model:
// - NO secret key in the IPA and NO GitHub token in the Worker.
// - Baseline report authentication: non-exportable per-install P-256 key
//   (Secure Enclave on device) signs canonical report + server nonce via ECDSA.
//   Signature is verified BEFORE any KV writes happen, so forged spam from PCs
//   without valid signatures costs zero KV write quota.
// - One-time nonce replay window (10 minutes), single-use marked in KV only after
//   signature verification passes.
// - IP limits: 4/hour and 8/day per IPv4 /32 and IPv6 /64 prefix (privacy-address
//   rotation on one subnet cannot bypass limits). Raw IPs are never stored; only
//   salted SHA-256 hashes in expiring TTL keys, excluded from /summary.
// - Vote dedupe: a given public key can vote at most ONCE per (machine, build).
// - Optional Apple App Attest: POST /attest verifies Apple's cert chain against
//   the pinned Apple App Attestation Root CA, nonce binding, rpId and AAGUID.
//   Reports carrying a valid assertion for that attested key increment
//   `attested_count` in addition to `count`. App Attest failure NEVER drops a
//   baseline-valid report.
// - Manifest allowlist: pairs outside compat-allowed-pairs.json and mismatched
//   kernel SHA-256 are rejected when allowlist data is reachable. Table generator
//   ALSO re-filters against the repo's allowlist on every run.

const ALLOWED_KEYS = [
  'v', 'app', 'app_build', 'machine', 'board', 'ios', 'build',
  'kernel_sha256', 'tier', 'outcome', 'ts',
].sort();
const ALLOWED_KEY_SET = new Set(ALLOWED_KEYS);
const TIERS = new Set(['supported', 'experimental', 'beta_files']);
const OUTCOMES = new Set(['krw_verified', 'springboard_rc_ok']);

const MAX_BODY = 24576;
const MAX_ATTEST_BODY = 32768;
const IP_HOURLY_MAX = 4;
const IP_DAILY_MAX = 8;
const ATTEST_IP_HOURLY_MAX = 8;
const ATTEST_IP_DAILY_MAX = 16;
const NONCE_TTL_SEC = 600;
const AGG_PREFIX = 'agg:v2:';

// Pinned Apple App Attestation Root CA (DER, base64) from
// https://www.apple.com/certificateauthority/Apple_App_Attestation_Root_CA.pem
const APPLE_APP_ATTEST_ROOT_DER_B64 = 'MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYwJAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwKQXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNaFw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlvbiBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9ybmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdhNbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9auYen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijVoyFraWVIyd/dganmrduC1bmTBGwD';

const DEFAULT_ALLOWED_PAIRS_URLS = [
  'https://raw.githubusercontent.com/kolbicz/Cyanide-terminus/main/compat-allowed-pairs.json',
  'https://raw.githubusercontent.com/kolbicz/Cyanide-terminus/beta-10-changes/compat-allowed-pairs.json',
];
const DEFAULT_APP_IDS = ['LPYXN7JAC8.com.zeroxjf.ios-cyanide1'];
const NONCE_EXT_OID_HEX = '2a864886f763640802';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

// ---------------- base64 / bytes helpers (no Node Buffer dependency) ----------------

function b64ToBytes(s) {
  let t = String(s || '').replace(/-/g, '+').replace(/_/g, '/').replace(/\s+/g, '');
  while (t.length % 4) t += '=';
  const bin = atob(t);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesToB64(bytes) {
  let bin = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

function bytesToB64Url(bytes) {
  return bytesToB64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function bytesToHex(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i++) s += bytes[i].toString(16).padStart(2, '0');
  return s;
}

function bytesEq(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

const enc = new TextEncoder();
async function sha256Bytes(data) {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

function concatBytes(a, b) {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

export async function pairFingerprint(machine, build) {
  const h = await sha256Bytes(enc.encode(`cyanide-compat-fp-v1:${machine}|${build}`));
  return bytesToHex(h.subarray(0, 8));
}

function jsonResponse(body, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS, ...extraHeaders },
  });
}

// ---------------- payload & canonical message ----------------

function isStr(v, min, max) {
  return typeof v === 'string' && v.length >= min && v.length <= max;
}

export function validateReport(obj) {
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return 'report must be a JSON object';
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
  if (!isStr(obj.ts, 10, 10) || !/^\d{4}-\d{2}-\d{2}$/.test(obj.ts)) return 'bad ts';
  return null;
}

export function canonicalReportString(report) {
  return [
    String(report.v), report.app, report.app_build, report.machine, report.board,
    report.ios, report.build, report.kernel_sha256, report.tier, report.outcome, report.ts,
  ].join('\n');
}

export function reportMessageBytes(report, nonce) {
  return enc.encode(canonicalReportString(report) + '\n' + nonce);
}

// ---------------- nonce (stateless format, zero KV on issue) ----------------

export function makeNonce(nowSec = Math.floor(Date.now() / 1000)) {
  const out = new Uint8Array(20);
  new DataView(out.buffer).setUint32(0, nowSec + NONCE_TTL_SEC, false);
  crypto.getRandomValues(out.subarray(4));
  return bytesToB64Url(out);
}

export function nonceWindowValid(nonce, nowSec = Math.floor(Date.now() / 1000)) {
  if (typeof nonce !== 'string' || nonce.length < 24 || nonce.length > 32 || !/^[A-Za-z0-9_-]+$/.test(nonce)) return false;
  let raw;
  try { raw = b64ToBytes(nonce); } catch (_) { return false; }
  if (raw.length !== 20) return false;
  const exp = new DataView(raw.buffer, raw.byteOffset, raw.byteLength).getUint32(0, false);
  return exp >= nowSec && exp <= nowSec + NONCE_TTL_SEC + 60;
}

async function burnNonceIfUnused(kv, nonce) {
  const h = bytesToHex(await sha256Bytes(enc.encode(nonce)));
  const key = `usednonce:${h}`;
  if (await kv.get(key)) return false;
  await kv.put(key, '1', { expirationTtl: NONCE_TTL_SEC + 60 });
  return true;
}

// ---------------- IP hashing (/32 for IPv4, /64 for IPv6) ----------------

function normalizeIpPrefix(rawIp) {
  let ip = String(rawIp || '').split('%')[0].trim();
  if (!ip) return 'unknown/0';
  if (ip.includes(':')) {
    // IPv4-mapped IPv6 ::ffff:a.b.c.d -> treat as IPv4
    const low = ip.toLowerCase();
    if (low.startsWith('::ffff:') && low.slice(7).includes('.')) return `${low.slice(7)}/32`;
    const dbl = ip.split('::');
    if (dbl.length > 2) return 'invalid/0';
    const parsePart = (s) => (s ? s.split(':').filter(Boolean) : []);
    let groups;
    if (dbl.length === 2) {
      const left = parsePart(dbl[0]), right = parsePart(dbl[1]);
      const zeros = Math.max(0, 8 - left.length - right.length);
      groups = [...left, ...Array(zeros).fill('0'), ...right];
    } else {
      groups = parsePart(ip);
    }
    if (groups.length !== 8) return 'invalid/0';
    const prefix4 = groups.slice(0, 4).map(g => parseInt(g || '0', 16).toString(16).padStart(4, '0'));
    if (prefix4.some(g => g.includes('NaN'))) return 'invalid/0';
    return `${prefix4.join(':')}/64`;
  }
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) return 'invalid/0';
  return `${ip}/32`;
}

export async function ipHash(request, env) {
  const ip = request.headers.get('CF-Connecting-IP') || request.headers.get('x-forwarded-for') || 'unknown';
  const salt = (env && env.RATE_SALT) || 'cyanide-compat-rate-v1';
  const data = enc.encode(`${salt}:${normalizeIpPrefix(ip.split(',')[0])}`);
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest)).slice(0, 12).map(b => b.toString(16).padStart(2, '0')).join('');
}

async function consumeRateLimit(kv, key, hourMax, dayMax) {
  const now = new Date();
  const hk = now.toISOString().slice(0, 13);
  const dk = now.toISOString().slice(0, 10);
  const cur = (await kv.get(key, { type: 'json' })) || {};
  const hc = cur.h === hk ? Number(cur.hc || 0) : 0;
  const dc = cur.d === dk ? Number(cur.dc || 0) : 0;
  if (hc >= hourMax) return { ok: false, scope: 'hour' };
  if (dc >= dayMax) return { ok: false, scope: 'day' };
  await kv.put(key, JSON.stringify({ h: hk, hc: hc + 1, d: dk, dc: dc + 1 }), { expirationTtl: 93600 });
  return { ok: true };
}

// ---------------- minimal CBOR + DER + X.509 helpers (pure WebCrypto) ----------------

function cborDecode(buf) {
  let off = 0;
  const readN = (n) => {
    if (off + n > buf.length) throw new Error('cbor eof');
    const s = buf.subarray(off, off + n);
    off += n;
    return s;
  };
  const readLen = (info) => {
    if (info < 24) return info;
    if (info === 24) return readN(1)[0];
    if (info === 25) { const b = readN(2); return (b[0] << 8) | b[1]; }
    if (info === 26) { const b = readN(4); return ((b[0] << 24) >>> 0) + b[1] * 65536 + b[2] * 256 + b[3]; }
    throw new Error('unsupported cbor length');
  };
  const item = () => {
    const b = readN(1)[0], major = b >> 5, info = b & 31;
    if (major === 0) return readLen(info);
    if (major === 1) return -1 - readLen(info);
    if (major === 2) return readN(readLen(info));
    if (major === 3) return new TextDecoder().decode(readN(readLen(info)));
    if (major === 4) { const n = readLen(info), a = []; for (let i = 0; i < n; i++) a.push(item()); return a; }
    if (major === 5) {
      const n = readLen(info), m = new Map();
      for (let i = 0; i < n; i++) { const k = item(), v = item(); m.set(k, v); }
      return m;
    }
    throw new Error('unsupported cbor major');
  };
  const out = item();
  if (off !== buf.length) throw new Error('trailing cbor bytes');
  return out;
}

function readTLV(buf, off) {
  if (off + 2 > buf.length) throw new Error('der eof');
  const tag = buf[off];
  let l = buf[off + 1], h = 2;
  if (l & 0x80) {
    const n = l & 0x7f;
    if (n === 0 || n > 4) throw new Error('bad der length');
    l = 0;
    for (let i = 0; i < n; i++) l = l * 256 + buf[off + 2 + i];
    h = 2 + n;
  }
  if (off + h + l > buf.length) throw new Error('der overrun');
  return { tag, start: off, content: off + h, end: off + h + l, len: l };
}

function tlvChildren(buf, tlv) {
  const out = [];
  let o = tlv.content;
  while (o < tlv.end) { const c = readTLV(buf, o); out.push(c); o = c.end; }
  if (o !== tlv.end) throw new Error('der child mismatch');
  return out;
}

function derEcdsaToRaw(derSig, size) {
  const seq = readTLV(derSig, 0);
  if (seq.tag !== 0x30 || seq.end !== derSig.length) throw new Error('bad sig seq');
  const [rT, sT] = tlvChildren(derSig, seq);
  const out = new Uint8Array(size * 2);
  const parts = [rT, sT];
  for (let i = 0; i < 2; i++) {
    const t = parts[i];
    if (!t || t.tag !== 0x02) throw new Error('bad int tag');
    let b = derSig.subarray(t.content, t.end);
    while (b.length > size && b[0] === 0) b = b.subarray(1);
    if (b.length > size || b.length === 0) throw new Error('int overflow');
    out.set(b, i * size + (size - b.length));
  }
  return out;
}

const HASH_INFO = {
  '2a8648ce3d040302': 'SHA-256',
  '2a8648ce3d040303': 'SHA-384',
};
const CURVE_INFO = {
  '2a8648ce3d030107': 'P-256',
  '2b81040022': 'P-384',
};

function parseCert(der) {
  const top = readTLV(der, 0);
  const [tbs, sigAlg, sigVal] = tlvChildren(der, top);
  const tc = tlvChildren(der, tbs);
  const i = (tc[0].tag === 0xa0) ? 1 : 0;
  const spki = tc[i + 5];
  if (!spki || spki.tag !== 0x30) throw new Error('bad spki');
  const spkiKids = tlvChildren(der, spki);
  const algKids = tlvChildren(der, spkiKids[0]);
  const curve = CURVE_INFO[bytesToHex(der.subarray(algKids[algKids.length - 1].content, algKids[algKids.length - 1].end))];
  if (!curve) throw new Error('unsupported curve');
  const bitStr = spkiKids[1];
  if (bitStr.tag !== 0x03 || der[bitStr.content] !== 0) throw new Error('bad spki bitstring');
  const pubRaw = der.slice(bitStr.content + 1, bitStr.end);
  const hashOid = tlvChildren(der, sigAlg)[0];
  const hashName = HASH_INFO[bytesToHex(der.subarray(hashOid.content, hashOid.end))];
  if (!hashName) throw new Error('unsupported sig alg');
  let nonceExt = null;
  for (let j = i + 6; j < tc.length; j++) {
    if (tc[j].tag === 0xa3) {
      const extSeq = tlvChildren(der, tc[j])[0];
      for (const ext of tlvChildren(der, extSeq)) {
        const ek = tlvChildren(der, ext);
        const oidT = ek[0];
        if (bytesToHex(der.subarray(oidT.content, oidT.end)) === NONCE_EXT_OID_HEX) {
          const oct = ek[ek.length - 1];
          const inner = der.slice(oct.content, oct.end);
          const innerTlv = readTLV(inner, 0);
          if (innerTlv.tag === 0x30) {
            for (const p of tlvChildren(inner, innerTlv)) {
              if (p.tag === 0x04 && p.len === 32) nonceExt = inner.slice(p.content, p.end);
              if (p.tag === 0xa1) {
                for (const q of tlvChildren(inner, p)) {
                  if (q.tag === 0x04 && q.len === 32) nonceExt = inner.slice(q.content, q.end);
                }
              }
            }
          } else if (innerTlv.tag === 0x04 && innerTlv.len === 32) {
            nonceExt = inner.slice(innerTlv.content, innerTlv.end);
          }
        }
      }
    }
  }
  return { tbsRaw: der.slice(tbs.start, tbs.end), sigDer: der.slice(sigVal.content + 1, sigVal.end), pubRaw, curve, hashName, nonceExt };
}

async function importP256(raw) {
  return crypto.subtle.importKey('raw', raw, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
}

async function verifyCertSignedBy(certDer, issuerDer) {
  const c = parseCert(certDer), iss = parseCert(issuerDer);
  const key = await crypto.subtle.importKey('raw', iss.pubRaw, { name: 'ECDSA', namedCurve: iss.curve }, false, ['verify']);
  const sigRaw = derEcdsaToRaw(c.sigDer, iss.curve === 'P-384' ? 48 : 32);
  return crypto.subtle.verify({ name: 'ECDSA', hash: c.hashName }, key, sigRaw, c.tbsRaw);
}

export function getAppleRootDer() {
  return b64ToBytes(APPLE_APP_ATTEST_ROOT_DER_B64);
}

export async function verifyBaselineSignature(pubkeyB64, sigB64, messageBytes) {
  try {
    const pub = b64ToBytes(pubkeyB64);
    const sig = b64ToBytes(sigB64);
    if (pub.length !== 65 || pub[0] !== 0x04 || sig.length !== 64) return false;
    const key = await importP256(pub);
    return await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, sig, messageBytes);
  } catch (_) {
    return false;
  }
}

function readAuthCounter(authData) {
  return ((authData[33] << 24) >>> 0) + (authData[34] << 16) + (authData[35] << 8) + authData[36];
}

export async function verifyAttestationObject({ attestationB64, keyIdB64, clientDataHash, appIds, allowAnyAppId = false, rootDer = getAppleRootDer() }) {
  try {
    if (!clientDataHash || clientDataHash.length !== 32) return { ok: false, error: 'bad client_data_hash' };
    const obj = cborDecode(b64ToBytes(attestationB64));
    if (!(obj instanceof Map) || obj.get('fmt') !== 'apple-appattest') return { ok: false, error: 'bad fmt' };
    const stmt = obj.get('attStmt'), authData = obj.get('authData');
    if (!(stmt instanceof Map) || !(authData instanceof Uint8Array) || authData.length < 87) return { ok: false, error: 'bad structure' };
    const x5c = stmt.get('x5c');
    if (!Array.isArray(x5c) || x5c.length !== 2 || !(x5c[0] instanceof Uint8Array) || !(x5c[1] instanceof Uint8Array)) {
      return { ok: false, error: 'bad x5c' };
    }
    if (!(await verifyCertSignedBy(x5c[0], x5c[1])) || !(await verifyCertSignedBy(x5c[1], rootDer))) {
      return { ok: false, error: 'cert_chain_invalid' };
    }
    const leaf = parseCert(x5c[0]);
    if (leaf.pubRaw.length !== 65 || leaf.pubRaw[0] !== 0x04) return { ok: false, error: 'bad leaf pubkey' };
    const keyIdBytes = b64ToBytes(keyIdB64);
    if (keyIdBytes.length !== 32) return { ok: false, error: 'bad key_id' };
    const pubHash = await sha256Bytes(leaf.pubRaw);
    if (!bytesEq(pubHash, keyIdBytes)) return { ok: false, error: 'key_hash_mismatch' };

    const credLen = (authData[53] << 8) | authData[54];
    if (credLen !== 32 || 55 + credLen > authData.length) return { ok: false, error: 'bad credential_id' };
    if (!bytesEq(authData.subarray(55, 55 + credLen), keyIdBytes)) return { ok: false, error: 'credential_mismatch' };
    if (readAuthCounter(authData) !== 0) return { ok: false, error: 'attest_counter_nonzero' };

    const expectedNonce = await sha256Bytes(concatBytes(authData, clientDataHash));
    if (!leaf.nonceExt || !bytesEq(leaf.nonceExt, expectedNonce)) return { ok: false, error: 'nonce_mismatch' };

    const rpIdHash = authData.subarray(0, 32);
    let matchedAppId = null;
    for (const id of appIds || []) {
      if (bytesEq(await sha256Bytes(enc.encode(id)), rpIdHash)) { matchedAppId = id; break; }
    }
    if (!matchedAppId && !allowAnyAppId) return { ok: false, error: 'rp_id_mismatch' };

    const aaguidAscii = new TextDecoder().decode(authData.subarray(37, 53));
    const isProd = aaguidAscii === 'appattest\0\0\0\0\0\0\0';
    const isDev = aaguidAscii === 'appattestdevelop';
    if (!isProd && !isDev) return { ok: false, error: 'bad_aaguid' };

    return {
      ok: true,
      pubkeyB64: bytesToB64(leaf.pubRaw),
      rpIdHashB64: bytesToB64(rpIdHash),
      appId: matchedAppId || '(custom)',
      env: isProd ? 'production' : 'development',
      counter: 0,
    };
  } catch (e) {
    return { ok: false, error: 'attest_parse_error' };
  }
}

export async function verifyAssertionObject({ assertionB64, pubkeyB64, clientDataHash, rpIdHashB64, previousCounter }) {
  try {
    if (!clientDataHash || clientDataHash.length !== 32) return { ok: false, error: 'bad client_data_hash' };
    const obj = cborDecode(b64ToBytes(assertionB64));
    if (!(obj instanceof Map)) return { ok: false, error: 'bad assertion map' };
    const sigDer = obj.get('signature'), authData = obj.get('authenticatorData');
    if (!(sigDer instanceof Uint8Array) || !(authData instanceof Uint8Array) || authData.length < 37) {
      return { ok: false, error: 'bad assertion fields' };
    }
    if (!bytesEq(authData.subarray(0, 32), b64ToBytes(rpIdHashB64))) return { ok: false, error: 'rp_id_mismatch' };
    const counter = readAuthCounter(authData);
    if (counter <= Number(previousCounter || 0)) return { ok: false, error: 'counter_replay' };
    // Apple App Attest signs nonce = SHA256(authData || clientDataHash) using the
    // message-signing variant (so SHA-256 is applied once more by WebCrypto).
    const nonce = await sha256Bytes(concatBytes(authData, clientDataHash));
    const key = await importP256(b64ToBytes(pubkeyB64));
    const sigRaw = derEcdsaToRaw(sigDer, 32);
    const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, sigRaw, nonce);
    return ok ? { ok: true, counter } : { ok: false, error: 'bad_signature' };
  } catch (_) {
    return { ok: false, error: 'assert_parse_error' };
  }
}

// ---------------- allowlist loading (cached) ----------------

let cachedAllowlist = { map: null, expiresAt: 0 };

async function loadAllowedPairs(env) {
  if (env && env.ALLOWED_PAIRS) {
    const raw = env.ALLOWED_PAIRS.pairs || env.ALLOWED_PAIRS;
    return raw;
  }
  const now = Date.now();
  if (cachedAllowlist.map && now < cachedAllowlist.expiresAt) return cachedAllowlist.map;
  const urls = env && env.ALLOWED_PAIRS_URL ? [env.ALLOWED_PAIRS_URL] : DEFAULT_ALLOWED_PAIRS_URLS;
  for (const u of urls) {
    try {
      const r = await fetch(u, { cf: { cacheTtl: 3600, cacheEverything: true } });
      if (r.ok) {
        const j = await r.json();
        const map = j && j.pairs ? j.pairs : null;
        if (map && typeof map === 'object') {
          cachedAllowlist = { map, expiresAt: now + 3600 * 1000 };
          return map;
        }
      }
    } catch (_) { /* try next */ }
  }
  // Keep last known good map past expiry if refresh fails; null means "never loaded".
  return cachedAllowlist.map || null;
}

function getAppIds(env) {
  const ids = [...DEFAULT_APP_IDS];
  if (env && typeof env.APP_ATTEST_APP_IDS === 'string') {
    for (const s of env.APP_ATTEST_APP_IDS.split(',')) {
      const t = s.trim();
      if (t && !ids.includes(t)) ids.push(t);
    }
  }
  return ids;
}

// ---------------- App Attest clientDataHash formula (shared with iOS) ----------------

export async function attestClientDataHash(nonce) {
  return sha256Bytes(enc.encode(`cyanide-app-attest:${nonce}`));
}

async function reportClientDataHash(report, nonce) {
  return sha256Bytes(reportMessageBytes(report, nonce));
}

// ---------------- HTTP routes ----------------

async function handleAttest(request, env, kv) {
  let body;
  try { body = await request.json(); } catch (_) { return jsonResponse({ error: 'invalid_json' }, 400); }
  if (!body || typeof body !== 'object') return jsonResponse({ error: 'bad_body' }, 400);
  if (!nonceWindowValid(body.nonce)) return jsonResponse({ error: 'bad_or_expired_nonce' }, 400);
  if (typeof body.key_id !== 'string' || body.key_id.length < 40 || body.key_id.length > 48) {
    return jsonResponse({ error: 'bad_key_id' }, 400);
  }
  if (typeof body.attestation !== 'string' || body.attestation.length < 100 || body.attestation.length > 22000) {
    return jsonResponse({ error: 'bad_attestation' }, 400);
  }

  const iph = await ipHash(request, env);
  const rl = await consumeRateLimit(kv, `rli:${iph}`, ATTEST_IP_HOURLY_MAX, ATTEST_IP_DAILY_MAX);
  if (!rl.ok) return jsonResponse({ error: 'rate_limited', scope: rl.scope }, 429);

  if (!(await burnNonceIfUnused(kv, body.nonce))) {
    return jsonResponse({ error: 'nonce_already_used' }, 409);
  }

  const cHash = await attestClientDataHash(body.nonce);
  const res = await verifyAttestationObject({
    attestationB64: body.attestation,
    keyIdB64: body.key_id,
    clientDataHash: cHash,
    appIds: getAppIds(env),
    allowAnyAppId: env && env.APP_ATTEST_ALLOW_ANY_APPID === '1',
  });
  if (!res.ok) return jsonResponse({ error: res.error }, 400);

  const today = new Date().toISOString().slice(0, 10);
  const rec = {
    pubkey: res.pubkeyB64, rpIdHash: res.rpIdHashB64, app_id: res.appId, env: res.env,
    counter: 0, first_seen: today,
  };
  await kv.put(`aa:${body.key_id}`, JSON.stringify(rec));
  return jsonResponse({ ok: true, key_id: body.key_id, env: res.env });
}

async function handleReport(request, env, kv) {
  let body;
  try { body = await request.json(); } catch (_) { return jsonResponse({ error: 'invalid_json' }, 400); }
  if (!body || typeof body !== 'object') return jsonResponse({ error: 'bad_body' }, 400);
  const repErr = validateReport(body.report);
  if (repErr) return jsonResponse({ error: repErr }, 400);
  const report = body.report;
  if (!nonceWindowValid(body.nonce)) return jsonResponse({ error: 'bad_or_expired_nonce' }, 400);

  // Verify ECDSA signature BEFORE touching KV: forged spam costs 0 KV writes.
  const msg = reportMessageBytes(report, body.nonce);
  if (!(await verifyBaselineSignature(body.pubkey, body.sig, msg))) {
    return jsonResponse({ error: 'invalid_signature' }, 401);
  }

  // Manifest allowlist & SHA check when allowlist data is available.
  const allowed = await loadAllowedPairs(env);
  if (allowed) {
    const entry = allowed[`${report.machine}|${report.build}`];
    if (!entry) return jsonResponse({ error: 'pair_not_allowlisted' }, 403);
    if (entry.sha256 && report.kernel_sha256 !== entry.sha256) {
      return jsonResponse({ error: 'kernel_sha_mismatch' }, 400);
    }
  }

  const pubHash = bytesToHex(await sha256Bytes(b64ToBytes(body.pubkey)));
  const voteKey = `vote:${pubHash}:${report.machine}:${report.build}`;
  if (await kv.get(voteKey)) {
    await burnNonceIfUnused(kv, body.nonce);
    return jsonResponse({ ok: true, duplicate: true, recorded: 0 });
  }

  if (!(await burnNonceIfUnused(kv, body.nonce))) {
    return jsonResponse({ error: 'nonce_already_used' }, 409);
  }

  const iph = await ipHash(request, env);
  const rl = await consumeRateLimit(kv, `rlr:${iph}`, IP_HOURLY_MAX, IP_DAILY_MAX);
  if (!rl.ok) return jsonResponse({ error: 'rate_limited', scope: rl.scope }, 429);

  // Optional App Attest assertion: upgrades trust badge, never drops report.
  let attested = false;
  if (body.aa && typeof body.aa === 'object' && typeof body.aa.key_id === 'string' && typeof body.aa.assertion === 'string') {
    try {
      const aaRec = (await kv.get(`aa:${body.aa.key_id}`, { type: 'json' }));
      if (aaRec && aaRec.pubkey && aaRec.rpIdHash) {
        const res = await verifyAssertionObject({
          assertionB64: body.aa.assertion,
          pubkeyB64: aaRec.pubkey,
          clientDataHash: await reportClientDataHash(report, body.nonce),
          rpIdHashB64: aaRec.rpIdHash,
          previousCounter: aaRec.counter || 0,
        });
        if (res.ok) {
          attested = true;
          aaRec.counter = res.counter;
          await kv.put(`aa:${body.aa.key_id}`, JSON.stringify(aaRec));
        }
      }
    } catch (_) { /* fall through as unattested */ }
  }

  // Permanently dedupe this key for this (machine, build).
  await kv.put(voteKey, String(Date.now()));

  const today = new Date().toISOString().slice(0, 10);
  const aggKey = `${AGG_PREFIX}${report.machine}:${report.build}`;
  const existing = (await kv.get(aggKey, { type: 'json' })) || null;
  const apps = (existing && existing.apps && typeof existing.apps === 'object') ? { ...existing.apps } : {};
  const appKey = `${report.app} (${report.app_build})`;
  apps[appKey] = (apps[appKey] || 0) + 1;
  const appKeys = Object.keys(apps);
  if (appKeys.length > 12) {
    appKeys.sort((a, b) => apps[b] - apps[a]);
    for (const k of appKeys.slice(12)) delete apps[k];
  }
  const entry = {
    machine: report.machine,
    build: report.build,
    count: (existing && Number.isInteger(existing.count) ? existing.count : 0) + 1,
    full_count: (existing && Number.isInteger(existing.full_count) ? existing.full_count : 0)
      + (report.outcome === 'springboard_rc_ok' ? 1 : 0),
    attested_count: (existing && Number.isInteger(existing.attested_count) ? existing.attested_count : 0) + (attested ? 1 : 0),
    first_seen: existing && existing.first_seen ? (existing.first_seen < today ? existing.first_seen : today) : today,
    last_seen: today,
    apps,
  };
  await kv.put(aggKey, JSON.stringify(entry));
  return jsonResponse({ ok: true, recorded: 1, attested });
}

export async function handleFetch(request, env) {
  const kv = env && env.COMPAT_KV;
  const url = new URL(request.url);
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (url.pathname === '/' && request.method === 'GET') {
    return jsonResponse({ ok: true, service: 'cyanide-compat-telemetry', schema: 2 });
  }
  // /challenge writes NOTHING to KV (unlimited read-side endpoint, bounded only by
  // Cloudflare's 100k/day Worker request quota on the free plan).
  if (url.pathname === '/challenge' && request.method === 'POST') {
    return jsonResponse({ nonce: makeNonce(), expires_in: NONCE_TTL_SEC });
  }
  if (!kv) return jsonResponse({ error: 'kv_not_configured' }, 503);

  if (url.pathname === '/attest' && request.method === 'POST') {
    const ctype = (request.headers.get('content-type') || '').toLowerCase();
    if (!ctype.includes('application/json')) return jsonResponse({ error: 'content_type_must_be_json' }, 415);
    const raw = await request.text();
    if (raw.length > MAX_ATTEST_BODY) return jsonResponse({ error: 'body_too_large' }, 413);
    let parsed = null;
    try { parsed = JSON.parse(raw); } catch (_) { return jsonResponse({ error: 'invalid_json' }, 400); }
    return handleAttest(new Request(request.url, { method: 'POST', headers: request.headers, body: JSON.stringify(parsed) }), env, kv);
  }
  if (url.pathname === '/report' && request.method === 'POST') {
    const ctype = (request.headers.get('content-type') || '').toLowerCase();
    if (!ctype.includes('application/json')) return jsonResponse({ error: 'content_type_must_be_json' }, 415);
    const raw = await request.text();
    if (raw.length > MAX_BODY) return jsonResponse({ error: 'body_too_large' }, 413);
    let parsed = null;
    try { parsed = JSON.parse(raw); } catch (_) { return jsonResponse({ error: 'invalid_json' }, 400); }
    return handleReport(new Request(request.url, { method: 'POST', headers: request.headers, body: JSON.stringify(parsed) }), env, kv);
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
        if (val && val.machine && val.build) {
          val.full_count = Number.isInteger(val.full_count) ? val.full_count : 0;
          val.fingerprint = await pairFingerprint(val.machine, val.build);
          entries.push(val);
        }
      }
      cursor = page.list_complete ? undefined : page.cursor;
      pages++;
    } while (cursor && pages < 20);
    entries.sort((a, b) => a.machine.localeCompare(b.machine) || a.build.localeCompare(b.build));
    return jsonResponse(
      { schema: 2, generated_at: new Date().toISOString(), entries },
      200,
      { 'Cache-Control': 'public, max-age=300' },
    );
  }

  return jsonResponse({ error: 'not_found' }, 404);
}

export default {
  async fetch(request, env) {
    return handleFetch(request, env);
  },
};
