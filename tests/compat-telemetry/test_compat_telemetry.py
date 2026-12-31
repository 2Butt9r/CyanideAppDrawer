#!/usr/bin/env python3
"""End-to-end tests for Cyanide compatibility telemetry (schema 2).

- ObjC core compiled and executed on macOS host (ephemeral P-256 signing key).
- ObjC-produced signatures are verified by worker.js directly and through its
  real /report HTTP handler and /summary output (cross-language parity).
- worker.js App Attest verification tested against real Apple-issued attestation
  and assertion fixtures plus synthetically signed assertion CBOR flows.
- Rate limits (/32 and /64), per-key vote dedupe, nonce replay, zero-KV-write on
  forged signatures, manifest allowlist/tier/SHA enforcement, overrides, and
  outage preservation.
"""
import base64
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKER = ROOT / 'scripts/compat-telemetry/worker.js'
GEN = ROOT / 'scripts/compat-telemetry/generate_table.py'
GEN_ALLOW = ROOT / 'scripts/compat-telemetry/gen_allowed_pairs.py'
ALLOWLIST_JSON = ROOT / 'compat-allowed-pairs.json'
FIXTURE_JSON = pathlib.Path(__file__).resolve().parent / 'app_attest_fixture.json'


def node_bin():
    n = shutil.which('node')
    if not n:
        raise unittest.SkipTest('node not available')
    return n


def run_node(script, *args):
    r = subprocess.run([node_bin(), '--input-type=module', '-e', script, *[str(a) for a in args]],
                       capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise AssertionError(f'node failed:\n{r.stdout}\n{r.stderr}')
    return r.stdout


def make_valid_nonce():
    exp = int(time.time()) + 600
    raw = exp.to_bytes(4, 'big') + b'\x2a' * 16
    return base64.urlsafe_b64encode(raw).decode().rstrip('=')


class CompatTelemetryTests(unittest.TestCase):

    def test_objc_core_privacy_signing_and_cross_language_worker(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            prefix = tmp / 'prefix.h'
            prefix.write_text(
                '#import <Foundation/Foundation.h>\n#include <stddef.h>\n'
                'NSUserDefaults *CompatTestGetDefaults(void);\n'
                'int fake_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);\n'
            )
            harness = tmp / 'harness.m'
            harness.write_text(r'''
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <string.h>
#include <assert.h>
#import "compat_telemetry.h"

static NSUserDefaults *gTestDefaults = nil;
static int gMode = 0;

NSUserDefaults *CompatTestGetDefaults(void) { return gTestDefaults; }

int fake_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    if (newp || newlen != 0) return -1;
    const char *val = "";
    if (strcmp(name, "hw.machine") == 0) val = "iPad12,1";
    else if (strcmp(name, "hw.model") == 0) val = "J181AP";
    else if (strcmp(name, "kern.osversion") == 0) val = "24A446";
    else if (strcmp(name, "kern.osproductversion") == 0) val = "27.0.1";
    size_t n = strlen(val) + 1;
    if (*oldlenp < n) { *oldlenp = n; return -1; }
    memcpy(oldp, val, n);
    *oldlenp = n;
    return 0;
}

bool terminus_backend_file_tools_only(void) { return gMode == 2; }
const char *terminus_backend_experimental_identifier(void) { return gMode == 1 ? "iPad12,1|24A446" : NULL; }

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc >= 3);
        gTestDefaults = [[NSUserDefaults alloc] initWithSuiteName:
            [NSString stringWithFormat:@"CompatTest.%@", [[NSUUID UUID] UUIDString]]];

        NSString *expectedKeys = @"app, app_build, board, build, ios, kernel_sha256, machine, outcome, tier, ts, v";
        NSArray<NSNumber *> *modes = @[@0, @1, @2];
        NSArray<NSString *> *tiers = @[@"supported", @"experimental", @"beta_files"];
        for (NSUInteger i = 0; i < modes.count; i++) {
            gMode = modes[i].intValue;
            NSDictionary *p = CyanideCompatTelemetryBuildPayload(gTestDefaults);
            assert(p.count == 11);
            BOOL keysOk = [[[p.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "] isEqualToString:expectedKeys]; assert(keysOk);
            assert([p[@"tier"] isEqualToString:tiers[i]]);
            assert([p[@"outcome"] isEqualToString:@"krw_verified"]);
            assert([p[@"machine"] isEqualToString:@"iPad12,1"]);
            assert([p[@"board"] isEqualToString:@"J181AP"]);
            assert([p[@"kernel_sha256"] length] == 64);
        }
        gMode = 0;
        NSDictionary *payload = CyanideCompatTelemetryBuildPayload(gTestDefaults);

        // Reported-once, opt-out and master kill-switch semantics.
        assert(CyanideCompatTelemetryShouldAct(gTestDefaults));
        CyanideCompatTelemetryMarkPairReported(@"iPad12,1", @"24A446", gTestDefaults);
        assert(CyanideCompatTelemetryIsPairReported(@"iPad12,1", @"24A446", gTestDefaults));
        assert(!CyanideCompatTelemetryShouldAct(gTestDefaults));
        assert(CyanideCompatTelemetryShouldAct( [[NSUserDefaults alloc] initWithSuiteName:@"other-suite-should-not-exist-empty"] ));
        [gTestDefaults removeObjectForKey:@"CyanideCompatReportedPairs"];
        assert(CyanideCompatTelemetryShouldAct(gTestDefaults));
        CyanideCompatTelemetryMarkPairOptedOut(@"iPad12,1", @"24A446", gTestDefaults);
        assert(CyanideCompatTelemetryIsPairOptedOut(@"iPad12,1", @"24A446", gTestDefaults));
        assert(!CyanideCompatTelemetryShouldAct(gTestDefaults));
        [gTestDefaults removeObjectForKey:@"CyanideCompatOptOutPairs"];

        [gTestDefaults setObject:@NO forKey:@"CyanideCompatMasterEnabled"];
        assert(!CyanideCompatTelemetryShouldAct(gTestDefaults));
        [gTestDefaults setObject:@YES forKey:@"CyanideCompatMasterEnabled"];
        assert(CyanideCompatTelemetryShouldAct(gTestDefaults));

        assert(CyanideCompatTelemetryIsValidEndpoint(@"https://example.workers.dev"));
        assert(!CyanideCompatTelemetryIsValidEndpoint(@"http://example.workers.dev"));
        assert(!CyanideCompatTelemetryIsValidEndpoint(@"https://user:pw@example.workers.dev"));
        assert(!CyanideCompatTelemetryIsValidEndpoint(@"https://example.workers.dev?x=1"));
        assert(!CyanideCompatTelemetryIsValidEndpoint(@"https://example.workers.dev#frag"));

        // Canonical string exactness & cross-language signable payload.
        NSString *canon = CyanideCompatTelemetryCanonicalString(payload, @"NONCE");
        NSString *expectedPrefix = [NSString stringWithFormat:@"1\n%@\n%@\niPad12,1\nJ181AP\n27.0.1\n24A446\n%@\nsupported\nkrw_verified\n",
            payload[@"app"], payload[@"app_build"], payload[@"kernel_sha256"]];
        assert([[canon substringToIndex:expectedPrefix.length] isEqualToString:expectedPrefix]);
        assert([canon hasSuffix:@"\nNONCE"]);

        NSData *msg = CyanideCompatTelemetryReportMessageData(payload, @"NONCE");
        assert(msg.length > 32);

        NSString *nonce = @(argv[2]);

        NSData *ah = CyanideCompatTelemetryAppAttestClientDataHash(nonce);
        assert(ah.length == 32);

        // Fingerprint format + confirmed-table matching + local cache suppression.
        NSString *fp = CyanideCompatTelemetryPairFingerprint(@"iPad12,1", @"24A446");
        assert(fp.length == 16);
        assert([fp isEqualToString:CyanideCompatTelemetryPairFingerprint(@"iPad12,1", @"24A446")]);
        assert(![fp isEqualToString:CyanideCompatTelemetryPairFingerprint(@"iPhone12,1", @"24A446")]);

        NSString *fpOther = CyanideCompatTelemetryPairFingerprint(@"iPhone12,1", @"24B119");
        NSDictionary *table = @{ @"rows": @[
            @{ @"fingerprint": fp, @"machine": @"iPad12,1", @"build": @"24A446", @"tier": @"supported", @"full_count": @2 },
            // Kernel-R/W-only row (full_count 0) must NOT suppress prompts.
            @{ @"fingerprint": fpOther, @"machine": @"iPhone12,1", @"build": @"24B119", @"tier": @"supported", @"full_count": @0 },
            // Legacy row without fingerprint but with full_count >= 1 still confirms.
            @{ @"machine": @"iPhone12,3", @"build": @"24A446", @"tier": @"experimental", @"full_count": @1 },
            // Legacy row without full_count or fingerprint does NOT confirm.
            @{ @"machine": @"iPhone12,5", @"build": @"24A446", @"tier": @"supported" },
        ] };
        assert(CyanideCompatTelemetryTableConfirmsPair(@"iPad12,1", @"24A446", table));
        assert(!CyanideCompatTelemetryTableConfirmsPair(@"iPhone12,1", @"24B119", table)); // krw-only does not confirm
        assert(CyanideCompatTelemetryTableConfirmsPair(@"iPhone12,3", @"24A446", table)); // legacy full-pass row
        assert(!CyanideCompatTelemetryTableConfirmsPair(@"iPhone12,5", @"24A446", table));
        assert(!CyanideCompatTelemetryTableConfirmsPair(@"iPad12,1", @"24B119", table));

        assert(!CyanideCompatTelemetryIsLocallyConfirmed(@"iPad12,1", @"24A446", gTestDefaults));
        CyanideCompatTelemetryStoreConfirmedTable(table, gTestDefaults);
        assert(CyanideCompatTelemetryIsLocallyConfirmed(@"iPad12,1", @"24A446", gTestDefaults));
        assert(!CyanideCompatTelemetryIsLocallyConfirmed(@"iPhone12,1", @"24B119", gTestDefaults));
        if (CyanideCompatTelemetryIsLocallyConfirmed(@"iPad12,1", @"24A446", gTestDefaults)) {
            CyanideCompatTelemetryMarkPairCompatible(@"iPad12,1", @"24A446", gTestDefaults);
        }
        assert(CyanideCompatTelemetryIsPairCompatible(@"iPad12,1", @"24A446", gTestDefaults));
        assert(!CyanideCompatTelemetryShouldAct(gTestDefaults));

        // Compatible fingerprint lock is permanent per fingerprint even if reported/optout cleared.
        [gTestDefaults removeObjectForKey:@"CyanideCompatReportedPairs"];
        [gTestDefaults removeObjectForKey:@"CyanideCompatOptOutPairs"];
        assert(CyanideCompatTelemetryIsPairCompatible(@"iPad12,1", @"24A446", gTestDefaults));
        assert(!CyanideCompatTelemetryShouldAct(gTestDefaults));

        // Full-pass session hook upgrades outcome on future BuildPayload calls.
        // Clear compatible lock on this local pair only so cross test can send to Worker.
        NSMutableDictionary *compatMap = [[gTestDefaults dictionaryForKey:@"CyanideCompatCompatibleFingerprints"] mutableCopy];
        [compatMap removeObjectForKey:fp];
        [gTestDefaults setObject:compatMap forKey:@"CyanideCompatCompatibleFingerprints"];
        [gTestDefaults removeObjectForKey:@"CyanideCompatReportedPairs"];
        assert(CyanideCompatTelemetryShouldAct(gTestDefaults));

        CyanideCompatTelemetryOnSpringBoardRemoteCallVerified();
        NSDictionary *upgraded = CyanideCompatTelemetryBuildPayload(gTestDefaults);
        assert([upgraded[@"outcome"] isEqualToString:@"springboard_rc_ok"]);
        payload = upgraded;
        NSString *pub1 = nil, *sig1 = nil, *pub2 = nil, *sig2 = nil;
        NSData *signedData = CyanideCompatTelemetryReportMessageData(payload, nonce);
        assert(CyanideCompatTelemetrySignMessage(signedData, &pub1, &sig1));
        assert(CyanideCompatTelemetrySignMessage(signedData, &pub2, &sig2));
        assert([pub1 isEqualToString:pub2]); // persistent per-install key
        assert([[NSData alloc] initWithBase64EncodedString:pub1 options:0].length == 65);
        assert([[NSData alloc] initWithBase64EncodedString:sig1 options:0].length == 64);
        NSDictionary *out = @{ @"report": payload, @"nonce": nonce, @"pubkey": pub1, @"sig": sig1, @"fp": fp };
        NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
        assert([json writeToFile:@(argv[1]) atomically:YES]);
        puts("objc core checks passed");
    }
    return 0;
}
''')
            exe = tmp / 'harness'
            cr = subprocess.run([
                'clang', '-fobjc-arc', '-fblocks', '-Wall',
                '-DCOMPAT_TELEMETRY_TESTING',
                '-DCOMPAT_TELEMETRY_DEFAULTS=CompatTestGetDefaults()',
                '-DCOMPAT_TELEMETRY_SYSCTL=fake_sysctlbyname',
                '-include', str(prefix),
                '-I', str(ROOT / 'Cyanide/kexploit'),
                '-I', str(ROOT / 'Cyanide/terminus/sources/krw'),
                str(ROOT / 'Cyanide/kexploit/compat_telemetry.m'), str(harness),
                '-framework', 'Foundation', '-framework', 'Security', '-o', str(exe),
            ], capture_output=True, text=True)
            self.assertEqual(cr.returncode, 0, cr.stderr)
            cross_out = tmp / 'cross.json'
            r = subprocess.run([str(exe), str(cross_out), make_valid_nonce()], capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('objc core checks passed', r.stdout)

            # Now verify the ObjC signature and HTTP /report flow in worker.js (Node WebCrypto).
            node_script = r'''
import fs from 'node:fs';
const workerPath = process.argv[1];
const crossPath = process.argv[2];
const allowPath = process.argv[3];
const w = await import(workerPath);
const cross = JSON.parse(fs.readFileSync(crossPath, 'utf8'));
const allowedPairs = JSON.parse(fs.readFileSync(allowPath, 'utf8'));

if (!(await w.verifyBaselineSignature(cross.pubkey, cross.sig, w.reportMessageBytes(cross.report, cross.nonce)))) {
  throw new Error('ObjC ECDSA signature failed WebCrypto verification in worker.js');
}
const tampered = { ...cross.report, ios: '27.0.2' };
if (await w.verifyBaselineSignature(cross.pubkey, cross.sig, w.reportMessageBytes(tampered, cross.nonce))) {
  throw new Error('Tampered payload verified - must not happen');
}
// Canonical string cross-check between JS and ObjC expectations.
const c = w.canonicalReportString(cross.report);
if (c.split('\n').length !== 11 || !c.startsWith('1\n')) throw new Error('bad canonical format: ' + JSON.stringify(c));

class MockKV {
  constructor() { this.store = new Map(); this.puts = []; }
  async get(key, opts) {
    if (!this.store.has(key)) return null;
    const v = this.store.get(key);
    return (opts && typeof opts === 'object' && opts.type === 'json') ? JSON.parse(v) : v;
  }
  async put(key, value, options) {
    this.store.set(key, String(value));
    this.puts.push({ key, value: String(value), options: options || null });
  }
  async list({ prefix = '', limit = 1000, cursor } = {}) {
    const keys = [...this.store.keys()].filter(k => k.startsWith(prefix)).sort();
    const start = cursor ? Number(cursor) : 0;
    const slice = keys.slice(start, start + limit).map(name => ({ name }));
    return { keys: slice, list_complete: start + limit >= keys.length, cursor: start + limit < keys.length ? String(start + limit) : undefined };
  }
}
const kv = new MockKV();
const env = { COMPAT_KV: kv, RATE_SALT: 'test-secret-salt-value-0123456789', ALLOWED_PAIRS: allowedPairs };
const req = (body, ip = '203.0.113.9') => new Request('https://collector.test/report', {
  method: 'POST', headers: { 'content-type': 'application/json', 'CF-Connecting-IP': ip }, body: JSON.stringify(body),
});
const r1 = await w.handleFetch(req(cross), env);
const j1 = await r1.json();
if (r1.status !== 200 || j1.recorded !== 1) throw new Error('ObjC report rejected by /report: ' + r1.status + ' ' + JSON.stringify(j1));

// /summary must only expose aggregate counts (no public keys, key hashes, nonces or IPs).
const sr = await w.handleFetch(new Request('https://collector.test/summary'), env);
const sj = await sr.json();
const row = sj.entries.find(e => e.machine === cross.report.machine && e.build === cross.report.build);
if (!row || row.count !== 1 || row.full_count !== 1 || row.attested_count !== 0) throw new Error('summary missing row: ' + JSON.stringify(sj));
for (const [k, v] of kv.store) {
  if (v.includes('203.0.113.9') || v.includes(cross.pubkey) || k.includes('203.0.113.9')) {
    throw new Error('privacy leak in KV: ' + k);
  }
}
// Replaying identical ObjC report must dedupe (same key+pair) and not increment count.
const r2 = await w.handleFetch(req(cross, '198.51.100.2'), env);
const j2 = await r2.json();
if (r2.status !== 200 || !j2.duplicate || j2.recorded !== 0) throw new Error('replay not deduped: ' + JSON.stringify(j2));
console.log('cross-language ObjC->Worker signature & HTTP flow verified');
'''
            out = run_node(node_script, WORKER, cross_out, ALLOWLIST_JSON)
            self.assertIn('cross-language ObjC->Worker signature & HTTP flow verified', out)

            # 3-way fingerprint parity: ObjC == Worker JS == Python generator, and /summary emits it.
            import importlib.util
            spec = importlib.util.spec_from_file_location('gen_table', GEN)
            gt = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(gt)
            cross_doc = json.loads(cross_out.read_text())
            self.assertEqual(cross_doc['fp'], gt.pair_fingerprint(cross_doc['report']['machine'], cross_doc['report']['build']))
            js_fp_out = run_node(
                'const w = await import(process.argv[1]); console.log(await w.pairFingerprint("iPad12,1", "24A446"));',
                WORKER,
            ).strip()
            self.assertEqual(js_fp_out, cross_doc['fp'])

    def test_worker_app_attest_real_fixtures_and_attested_reports(self):
        self.run_attested_flow_node()

    def run_attested_flow_node(self):
        node_script = r'''
import fs from 'node:fs';
import crypto from 'node:crypto';
const w = await import(process.argv[1]);
const fx = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const sha256 = b => new Uint8Array(crypto.createHash('sha256').update(b).digest());
const fromB64 = s => new Uint8Array(Buffer.from(s.replace(/-/g, '+').replace(/_/g, '/'), 'base64'));

// --- Real Apple fixture crypto checks ---
const att = await w.verifyAttestationObject({
  attestationB64: fx.attestationObject, keyIdB64: fx.keyID,
  clientDataHash: sha256(fromB64(fx.clientData)), appIds: [fx.appID],
});
if (!att.ok || att.counter !== 0 || att.env !== 'development') throw new Error('real attestation failed: ' + JSON.stringify(att));
if (att.pubkeyB64 !== Buffer.from(fx.publicKeyHex, 'hex').toString('base64')) throw new Error('pubkey mismatch');
if ((await w.verifyAttestationObject({
  attestationB64: fx.attestationObject, keyIdB64: fx.keyID,
  clientDataHash: sha256(fromB64(fx.clientData)), appIds: ['WRONGTEAM99.com.example.app'],
})).ok) throw new Error('wrong rpId accepted');
if ((await w.verifyAttestationObject({
  attestationB64: fx.attestationObject, keyIdB64: fx.keyID,
  clientDataHash: sha256(Buffer.from('wrong challenge')), appIds: [fx.appID],
})).ok) throw new Error('wrong challenge accepted');
if ((await w.verifyAttestationObject({
  attestationB64: fx.attestationObject, keyIdB64: fx.keyID.slice(0, 8) + (fx.keyID[8] === 'A' ? 'B' : 'A') + fx.keyID.slice(9),
  clientDataHash: sha256(fromB64(fx.clientData)), appIds: [fx.appID],
})).ok) throw new Error('wrong keyId accepted');

const asOk = await w.verifyAssertionObject({
  assertionB64: fx.assertion, pubkeyB64: att.pubkeyB64,
  clientDataHash: sha256(fromB64(fx.assertionClientData)),
  rpIdHashB64: att.rpIdHashB64, previousCounter: 0,
});
if (!asOk.ok || asOk.counter !== 3) throw new Error('real assertion failed: ' + JSON.stringify(asOk));
if ((await w.verifyAssertionObject({
  assertionB64: fx.assertion, pubkeyB64: att.pubkeyB64,
  clientDataHash: sha256(fromB64(fx.assertionClientData)),
  rpIdHashB64: att.rpIdHashB64, previousCounter: 3,
})).ok) throw new Error('counter replay accepted');
if ((await w.verifyAssertionObject({
  assertionB64: fx.assertion, pubkeyB64: att.pubkeyB64,
  clientDataHash: sha256(Buffer.from('other message')),
  rpIdHashB64: att.rpIdHashB64, previousCounter: 0,
})).ok) throw new Error('wrong message assertion accepted');

// --- Full HTTP flows with real WebCrypto ECDSA + CBOR encoding ---
function rawSigToDer(raw) {
  const toInt = (bytes) => {
    let i = 0; while (i < bytes.length - 1 && bytes[i] === 0) i++;
    let b = Buffer.from(bytes.subarray(i));
    if (b[0] & 0x80) b = Buffer.concat([Buffer.from([0]), b]);
    return Buffer.concat([Buffer.from([0x02, b.length]), b]);
  };
  const r = toInt(raw.subarray(0, 32));
  const s = toInt(raw.subarray(32, 64));
  return Buffer.concat([Buffer.from([0x30, r.length + s.length]), r, s]);
}
function cborHeader(major, len) {
  if (len < 24) return Buffer.from([(major << 5) | len]);
  if (len < 256) return Buffer.from([(major << 5) | 24, len]);
  return Buffer.from([(major << 5) | 25, (len >> 8) & 255, len & 255]);
}
function cborAssertion(sigDer, authData) {
  const k1 = Buffer.from('signature'), k2 = Buffer.from('authenticatorData');
  return Buffer.concat([
    Buffer.from([0xa2]), cborHeader(3, k1.length), k1, cborHeader(2, sigDer.length), sigDer,
    cborHeader(3, k2.length), k2, cborHeader(2, authData.length), authData,
  ]);
}

class MockKV {
  constructor() { this.store = new Map(); this.puts = []; }
  async get(key, opts) {
    if (!this.store.has(key)) return null;
    const v = this.store.get(key);
    return (opts && typeof opts === 'object' && opts.type === 'json') ? JSON.parse(v) : v;
  }
  async put(key, value, options) { this.store.set(key, String(value)); this.puts.push({ key, value: String(value), options }); }
  async list({ prefix = '', limit = 1000, cursor } = {}) {
    const keys = [...this.store.keys()].filter(k => k.startsWith(prefix)).sort();
    const start = cursor ? Number(cursor) : 0;
    return { keys: keys.slice(start, start + limit).map(name => ({ name })), list_complete: true };
  }
}
const kv = new MockKV();
const allowlist = { pairs: {
  'iPhone12,1|24A446': { tier: 'supported', sha256: 'a'.repeat(64) },
  'iPhone12,1|24B119': { tier: 'supported', sha256: '' },
  'iPhone12,1|24B156': { tier: 'supported', sha256: '' },
  'iPhone12,1|24B115': { tier: 'supported', sha256: '' },
  'iPhone12,3|24A446': { tier: 'supported', sha256: '' },
  'iPhone12,5|24A446': { tier: 'supported', sha256: '' },
  'iPhone12,8|24A446': { tier: 'supported', sha256: '' },
  'iPad12,1|24A446': { tier: 'experimental', sha256: '' },
  'iPad12,1|24B119': { tier: 'experimental', sha256: '' },
} };
const env = { COMPAT_KV: kv, RATE_SALT: 'secret-salt-1234567890abcdef', ALLOWED_PAIRS: allowlist };

async function makeKey() {
  const kp = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const pub = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
  return {
    priv: kp.privateKey, pubB64: Buffer.from(pub).toString('base64'),
    signB64: async (msg) => Buffer.from(new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, kp.privateKey, msg))).toString('base64'),
    signRaw: async (msg) => new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, kp.privateKey, msg)),
  };
}
if (w.validateReport({ v:1, app:'2.0.11', app_build:'1', machine:'iPhone12,1', board:'N104AP', ios:'27.0.1', build:'24A446', kernel_sha256:'', tier:'supported', outcome:'bogus', ts:'2026-12-31' }) === null) throw new Error('bogus outcome accepted');
const baseReport = {
  v: 1, app: '2.0.11', app_build: '2000011', machine: 'iPhone12,1', board: 'N104AP',
  ios: '27.0.1', build: '24A446', kernel_sha256: 'a'.repeat(64), tier: 'beta_files', outcome: 'krw_verified', ts: '2026-12-31',
};
async function makeBody(rep, keyObj, nonce, aaFn) {
  const msg = w.reportMessageBytes(rep, nonce);
  const body = { report: rep, pubkey: keyObj.pubB64, sig: await keyObj.signB64(msg), nonce };
  if (aaFn) body.aa = await aaFn(msg);
  return body;
}
async function freshNonce() {
  const r = await w.handleFetch(new Request('https://c.test/challenge', { method: 'POST' }), env);
  return (await r.json()).nonce;
}
async function postReport(body, ip = '203.0.113.1') {
  return w.handleFetch(new Request('https://c.test/report', {
    method: 'POST', headers: { 'content-type': 'application/json', 'CF-Connecting-IP': ip }, body: JSON.stringify(body),
  }), env);
}

// /challenge makes ZERO KV writes even with no KV configured and many calls.
const kvWritesBefore = kv.puts.length;
for (let i = 0; i < 10; i++) {
  const r = await w.handleFetch(new Request('https://c.test/challenge', { method: 'POST' }), {});
  if (r.status !== 200) throw new Error('challenge failed');
}
if (kv.puts.length !== kvWritesBefore) throw new Error('challenge wrote to KV');

// Forged signature (tampered sig) -> 401 and ZERO KV puts.
const keyA = await makeKey();
const nForged = await freshNonce();
const badBody = await makeBody(baseReport, keyA, nForged);
badBody.sig = badBody.sig.slice(0, 4) + (badBody.sig[4] === 'A' ? 'B' : 'A') + badBody.sig.slice(5);
const rf = await postReport(badBody);
if (rf.status !== 401) throw new Error('bad sig not 401');
if (kv.puts.length !== kvWritesBefore) throw new Error('forged signature caused KV writes: ' + (kv.puts.length - kvWritesBefore));

// Allowlist rejects unknown pair & wrong kernel SHA.
const repUnknown = { ...baseReport, machine: 'iPhone99,9' };
const rUnknown = await postReport(await makeBody(repUnknown, keyA, await freshNonce()));
if (rUnknown.status !== 403) throw new Error('unknown pair not rejected');
const repBadSha = { ...baseReport, kernel_sha256: 'b'.repeat(64) };
const rSha = await postReport(await makeBody(repBadSha, keyA, await freshNonce()));
if (rSha.status !== 400) throw new Error('wrong sha not rejected');

// App Attest enrolled key + real assertion -> attested:true, attested_count=1.
const rpIdStr = fx.appID;
const rpIdHash = sha256(Buffer.from(rpIdStr));
const aaKey = await makeKey();
const aaKeyIdB64 = Buffer.from(sha256(Buffer.from(aaKey.pubB64, 'base64'))).toString('base64');
kv.store.set('aa:' + aaKeyIdB64, JSON.stringify({
  pubkey: aaKey.pubB64, rpIdHash: Buffer.from(rpIdHash).toString('base64'), counter: 0,
}));
function assertionFn(counter) {
  return async (msgBytes) => {
    const cdHash = sha256(msgBytes);
    const auth = new Uint8Array(37);
    auth.set(rpIdHash, 0);
    new DataView(auth.buffer).setUint32(33, counter, false);
    const nonceDigest = sha256(Buffer.concat([Buffer.from(auth), Buffer.from(cdHash)]));
    const sigRaw = await aaKey.signRaw(nonceDigest); // WebCrypto hashes nonce again -> Apple's rule
    return {
      key_id: aaKeyIdB64,
      assertion: Buffer.from(cborAssertion(rawSigToDer(sigRaw), Buffer.from(auth))).toString('base64'),
    };
  };
}
// Note client used clientDataHash = SHA256(M) -> msgBytes IS M, so cdHash above matches.
const keyB = await makeKey();
const n1 = await freshNonce();
const bodyAttested = await makeBody({ ...baseReport, outcome: 'springboard_rc_ok' }, keyB, n1, assertionFn(1));
const rAtt = await postReport(bodyAttested, '203.0.113.20');
const jAtt = await rAtt.json();
if (rAtt.status !== 200 || jAtt.recorded !== 1 || jAtt.attested !== true) {
  throw new Error('attested report failed: ' + rAtt.status + ' ' + JSON.stringify(jAtt));
}

// A second baseline report with a STALE counter assertion still records baseline (attested:false).
const keyC = await makeKey();
const rStaleAa = await postReport(await makeBody({ ...baseReport }, keyC, await freshNonce(), assertionFn(1)), '203.0.113.21');
const jStale = await rStaleAa.json();
if (rStaleAa.status !== 200 || jStale.recorded !== 1 || jStale.attested !== false) {
  throw new Error('stale App Attest assertion should not drop baseline report: ' + JSON.stringify(jStale));
}

// Same keyB voting again with fresh nonce -> duplicate:true, count unchanged.
const rDup = await postReport(await makeBody({ ...baseReport }, keyB, await freshNonce()), '203.0.113.22');
const jDup = await rDup.json();
if (!jDup.duplicate || jDup.recorded !== 0) throw new Error('per-key dedupe failed');

// Nonce replay: a brand-new key reusing keyB's already-used nonce -> 409.
const keyNew = await makeKey();
const rNonceReplay = await postReport(await makeBody({ ...baseReport }, keyNew, n1), '203.0.113.23');
if (rNonceReplay.status !== 409) throw new Error('nonce replay not rejected with 409: got ' + rNonceReplay.status);

// Hourly rate limit: 4/hour per IPv4 -> first 4 allowed, 5th gets 429.
const hourPairs = ['24B119', '24B156', '24B115', '24B119'];
for (let i = 0; i < 4; i++) {
  const rep = { ...baseReport, build: hourPairs[i], kernel_sha256: '' };
  const r = await postReport(await makeBody(rep, await makeKey(), await freshNonce()), '203.0.113.50');
  if (r.status !== 200) throw new Error('unexpected hourly block at i=' + i);
}
// 4 unique builds? hourPairs[0] and [3] shared build but DIFFERENT keys -> both count toward IP limit.
const rOverHour = await postReport(await makeBody({ ...baseReport, build: '24B119', kernel_sha256: '' }, await makeKey(), await freshNonce()), '203.0.113.50');
if (rOverHour.status !== 429) throw new Error('5th hourly report from same IP not rate limited: ' + rOverHour.status);

// IPv6 /64: two different addresses in same /64 share ONE rate-limit bucket key.
const rlrBeforeV6 = [...kv.store.keys()].filter(k => k.startsWith('rlr:')).length;
for (const ip of ['2001:db8::1', '2001:db8::2']) {
  const r = await postReport(await makeBody({ ...baseReport, build: '24B156', kernel_sha256: '' }, await makeKey(), await freshNonce()), ip);
  if (r.status !== 200) throw new Error('v6 request failed ' + r.status);
}
const rlrAfterV6 = [...kv.store.keys()].filter(k => k.startsWith('rlr:')).length;
if (rlrAfterV6 !== rlrBeforeV6 + 1) throw new Error('IPv6 /64 not grouped: added ' + (rlrAfterV6 - rlrBeforeV6));
// A different /64 gets its own bucket.
await postReport(await makeBody({ ...baseReport, build: '24B115', kernel_sha256: '' }, await makeKey(), await freshNonce()), '2001:db8:0:1::1');
const rlrAfterV6b = [...kv.store.keys()].filter(k => k.startsWith('rlr:')).length;
if (rlrAfterV6b !== rlrAfterV6 + 1) throw new Error('different IPv6 /64 wrongly grouped');

// Daily limit (8/day): seed today's counter to 8 for an IP -> next report 429 scope day.
const dayReport = await postReport(await makeBody({ ...baseReport, build: '24B115', kernel_sha256: '' }, await makeKey(), await freshNonce()), '203.0.113.77');
const todayKey = new Date().toISOString().slice(0, 10);
const hourKey = new Date().toISOString().slice(0, 13);
let seeded = false;
for (const k of kv.store.keys()) {
  if (!k.startsWith('rlr:')) continue;
  const v = JSON.parse(kv.store.get(k));
  if (v.d === todayKey && v.dc > 0) {
    // Find the one belonging to 203.0.113.77 by matching last dc value (just created after v6 tests).
  }
}
// Simpler deterministic seed: compute ipHash via exported ipHash with matching header.
const h77 = await w.ipHash(new Request('https://c.test/', { headers: { 'CF-Connecting-IP': '203.0.113.77' } }), env);
kv.store.set('rlr:' + h77, JSON.stringify({ h: hourKey, hc: 0, d: todayKey, dc: 8 }));
const rDayOver = await postReport(await makeBody({ ...baseReport, build: '24B119', kernel_sha256: '' }, await makeKey(), await freshNonce()), '203.0.113.77');
const jDayOver = await rDayOver.json();
if (rDayOver.status !== 429 || jDayOver.scope !== 'day') throw new Error('daily limit failed: ' + rDayOver.status + ' ' + JSON.stringify(jDayOver));

// Privacy: no raw IP string or public keys stored in KV keys/values or exported in /summary.
for (const [k, v] of kv.store) {
  for (const ip of ['203.0.113.50', '2001:db8::', '203.0.113.77']) {
    if (k.includes(ip) || v.includes(ip)) throw new Error('raw IP leaked into KV');
  }
}
const sr = await w.handleFetch(new Request('https://c.test/summary'), env);
const sj = await sr.json();
const srow = sj.entries.find(e => e.machine === 'iPhone12,1' && e.build === '24A446');
if (!srow || srow.count !== 2 || srow.full_count !== 1 || srow.attested_count !== 1) throw new Error('summary counts wrong: ' + JSON.stringify(srow));
if (JSON.stringify(sj).includes('aa:') || JSON.stringify(sj).includes('pubkey')) throw new Error('summary leaked internal keys');

// /attest route validation & rate limit: 8 attempts per IP/hour then 429.
let saw429 = false;
for (let i = 0; i < 9; i++) {
  const r = await w.handleFetch(new Request('https://c.test/attest', {
    method: 'POST', headers: { 'content-type': 'application/json', 'CF-Connecting-IP': '198.51.100.90' },
    body: JSON.stringify({ nonce: await freshNonce(), key_id: 'A'.repeat(44), attestation: 'B'.repeat(200) }),
  }), env);
  if (r.status === 429) { saw429 = true; break; }
}
if (!saw429) throw new Error('/attest IP rate limit never triggered');
const rBadNonceAtt = await w.handleFetch(new Request('https://c.test/attest', {
  method: 'POST', headers: { 'content-type': 'application/json', 'CF-Connecting-IP': '198.51.100.91' },
  body: JSON.stringify({ nonce: 'bad', key_id: 'A'.repeat(44), attestation: 'B'.repeat(200) }),
}), env);
if (rBadNonceAtt.status !== 400) throw new Error('/attest bad nonce not 400');

console.log('App Attest real fixtures, assertions, rate limits, dedupe and privacy checks all passed');
'''
        out = run_node(node_script, WORKER, FIXTURE_JSON)
        self.assertIn('App Attest real fixtures', out)

    def test_table_generator_allowlist_tier_overrides_and_outage(self):
        allow = json.loads(ALLOWLIST_JSON.read_text())['pairs']
        sup_pair = next(k for k, v in allow.items() if v['tier'] == 'supported')
        exp_pair = next(k for k, v in allow.items() if v['tier'] == 'experimental')
        beta_pair = next(k for k, v in allow.items() if v['tier'] == 'beta_files')
        hide_pair = next(k for k in allow if k != sup_pair and allow[k]['tier'] == 'supported')
        confirm_pair = next(k for k in allow if k not in (sup_pair, hide_pair, exp_pair, beta_pair) and allow[k]['tier'] in ('supported', 'experimental'))

        sm, sb = sup_pair.split('|')
        em, eb = exp_pair.split('|')
        bm, bb = beta_pair.split('|')
        hm, hb = hide_pair.split('|')
        summary = {
            'schema': 2,
            'entries': [
                # Pair A: full-pass reports (full_count 1 + 1 = 2, count 2 + 1 = 3).
                {'machine': sm, 'build': sb, 'tier': 'beta_files', 'count': 2, 'full_count': 1, 'attested_count': 1,
                 'first_seen': '2026-12-20', 'last_seen': '2026-12-30', 'apps': {'2.0.11 (2000011)': 2}},
                {'machine': sm, 'build': sb, 'count': 1, 'full_count': 1, 'attested_count': 0,
                 'first_seen': '2026-12-25', 'last_seen': '2026-12-28', 'apps': {}},
                # Pair B: kernel-R/W-only (full_count 0) despite client claiming supported tier.
                {'machine': em, 'build': eb, 'tier': 'supported', 'count': 3, 'full_count': 0, 'attested_count': 0,
                 'first_seen': '2026-12-29', 'last_seen': '2026-12-31', 'apps': {}},
                # Beta tier row.
                {'machine': bm, 'build': bb, 'count': 1, 'full_count': 1, 'attested_count': 0,
                 'first_seen': '2026-12-30', 'last_seen': '2026-12-30', 'apps': {}},
                # Hidden pair.
                {'machine': hm, 'build': hb, 'count': 5, 'full_count': 5, 'attested_count': 5,
                 'first_seen': '2026-12-30', 'last_seen': '2026-12-30', 'apps': {}},
                # Forged pair.
                {'machine': 'iPhone99,9', 'build': '24A99999', 'tier': 'supported', 'count': 500, 'full_count': 500,
                 'attested_count': 500, 'first_seen': '2026-12-31', 'last_seen': '2026-12-31', 'apps': {}},
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            inp = tmp / 'summary.json'
            inp.write_text(json.dumps(summary))
            ov = tmp / 'overrides.json'
            ov.write_text(json.dumps({'schema': 1, 'confirm': [confirm_pair], 'hide': [hide_pair]}))
            md1, js1 = tmp / 'COMPATIBILITY.md', tmp / 'compat-data.json'
            cmd = ['python3', str(GEN), '--input', str(inp), '--repo-root', str(ROOT),
                   '--out-md', str(md1), '--out-json', str(js1), '--overrides', str(ov),
                   '--generated-at', '2026-12-31 00:00:00']
            subprocess.run(cmd, check=True, capture_output=True, text=True)
            text1, raw1 = md1.read_text(), js1.read_text()
            d = json.loads(raw1)
            s = d['summary']

            self.assertEqual(s['full_pass_pairs'], 2)   # Pair A (full_count 2) + owner-confirmed
            self.assertEqual(s['krw_only_pairs'], 1)    # Pair B (full_count 0)
            self.assertEqual(s['verified_krw_pairs'], 3)
            self.assertEqual(s['beta_files_pairs'], 1)
            self.assertEqual(s['attested_reports'], 1)
            self.assertEqual(s['hidden_pairs'], 1)
            self.assertEqual(s['unmatched_pairs_filtered'], 1)
            self.assertEqual(s['total_reports'], 3 + 3 + 1 + 0)

            self.assertNotIn('iPhone99,9', text1)
            self.assertIn('### Fully compatible — SpringBoard + RemoteCall verified', text1)
            self.assertIn('### Kernel R/W verified only — SpringBoard + RemoteCall not yet reported', text1)
            self.assertIn('| Supported (allowlist) | 2 | 3 | 1 |', text1)
            self.assertIn('| Experimental (opt-in) | 0 | 3 | — |', text1)
            rows_keys = {(r['machine'], r['build']) for r in d['rows']}
            self.assertNotIn((hm, hb), rows_keys)
            self.assertIn(tuple(confirm_pair.split('|')), rows_keys)
            self.assertIn('0*', text1)
            for r in d['rows']:
                self.assertIn('fingerprint', r)
                self.assertIn('full_count', r)
                self.assertIn('krw_only_count', r)

            # Determinism with fixed timestamp.
            subprocess.run(cmd, check=True, capture_output=True, text=True)
            self.assertEqual(md1.read_text(), text1)
            self.assertEqual(js1.read_text(), raw1)

            # Outage keeps existing files byte-identical.
            subprocess.run(['python3', str(GEN), '--url', 'http://127.0.0.1:1/summary',
                            '--out-md', str(md1), '--out-json', str(js1)], check=True, capture_output=True, text=True)
            self.assertEqual(md1.read_text(), text1)
            self.assertEqual(js1.read_text(), raw1)

    def test_allowlist_file_matches_compiled_gates(self):
        r = subprocess.run(['python3', str(GEN_ALLOW), '--check'], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == '__main__':
    unittest.main(verbosity=2)
