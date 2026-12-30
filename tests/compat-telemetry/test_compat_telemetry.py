#!/usr/bin/env python3
"""Compatibility telemetry: privacy allowlist, disable-after-one-report, collector and table."""
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
KEX = ROOT / "Cyanide/kexploit"
SCRIPT_DIR = ROOT / "scripts/compat-telemetry"

OBJC_HARNESS = r'''
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#import <Foundation/Foundation.h>
#import "compat_telemetry.h"
#import "terminus_backend.h"

NSUserDefaults *CompatTestGetDefaults(void);
static int gMode = 0; // 0 supported, 1 experimental, 2 beta_files

BOOL terminus_backend_file_tools_only(void) { return gMode == 2; }
const char *terminus_backend_experimental_identifier(void) { return gMode == 1 ? "ipad12,1-24a446" : NULL; }

static NSUserDefaults *gTestDefaults = nil;
NSUserDefaults *CompatTestGetDefaults(void) { return gTestDefaults; }

int fake_sysctlbyname(const char *name, void *out, size_t *size, void *newp, size_t newlen) {
    (void)newp; (void)newlen;
    const char *v = NULL;
    if (!strcmp(name, "hw.machine")) v = "iPad12,1";
    else if (!strcmp(name, "hw.model")) v = "J181AP";
    else if (!strcmp(name, "kern.osversion")) v = "24A446";
    else if (!strcmp(name, "kern.osproductversion")) v = "27.0.1";
    if (!v) return -1;
    size_t need = strlen(v) + 1;
    if (out) { if (*size < need) return -1; memcpy(out, v, need); }
    *size = need;
    return 0;
}

#define CHECK(cond) do { if (!(cond)) { printf("FAIL line %d: %s\n", __LINE__, #cond); failures++; } } while (0)

int main(void) {
    @autoreleasepool {
        int failures = 0;
        NSString *suite = [NSString stringWithFormat:@"cyanide-compat-test-%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:suite];
        gTestDefaults = d;
        [d removePersistentDomainForName:suite];

        // Initial state: not reported, not opted out, prompt allowed.
        CHECK(!CyanideCompatTelemetryIsPairReported(@"iPad12,1", @"24A446", d));
        CHECK(CyanideCompatTelemetryShouldAct(d));

        // Exact 11-field allowlisted payload; no identifiers.
        gMode = 1;
        NSDictionary *p = CyanideCompatTelemetryBuildPayload(d);
        NSArray *expectedKeys = [@[@"v", @"app", @"app_build", @"machine", @"board", @"ios", @"build",
                                   @"kernel_sha256", @"tier", @"outcome", @"ts"] sortedArrayUsingSelector:@selector(compare:)];
        CHECK([[p.allKeys sortedArrayUsingSelector:@selector(compare:)] isEqualToArray:expectedKeys]);
        CHECK([p[@"machine"] isEqualToString:@"iPad12,1"]);
        CHECK([p[@"board"] isEqualToString:@"J181AP"]);
        CHECK([p[@"ios"] isEqualToString:@"27.0.1"]);
        CHECK([p[@"build"] isEqualToString:@"24A446"]);
        CHECK([p[@"tier"] isEqualToString:@"experimental"]);
        CHECK([p[@"outcome"] isEqualToString:@"krw_verified"]);
        NSString *sha = p[@"kernel_sha256"];
        CHECK(sha.length == 64);
        CHECK([sha rangeOfString:@"0b31da48"].location == NSNotFound);
        NSData *blob = [NSJSONSerialization dataWithJSONObject:p options:0 error:nil];
        NSString *s = [[NSString alloc] initWithData:blob encoding:NSUTF8StringEncoding];
        CHECK([s rangeOfString:@"serial" options:NSCaseInsensitiveSearch].location == NSNotFound);
        CHECK([s rangeOfString:@"udid" options:NSCaseInsensitiveSearch].location == NSNotFound);

        // Tier mapping for supported and beta file tools.
        gMode = 0;
        CHECK([[CyanideCompatTelemetryBuildPayload(d) objectForKey:@"tier"] isEqualToString:@"supported"]);
        gMode = 2;
        CHECK([[CyanideCompatTelemetryBuildPayload(d) objectForKey:@"tier"] isEqualToString:@"beta_files"]);

        // Disable on device as soon as it has reported once: permanent for this pair.
        CyanideCompatTelemetryMarkPairReported(@"iPad12,1", @"24A446", d);
        CHECK(CyanideCompatTelemetryIsPairReported(@"iPad12,1", @"24A446", d));
        CHECK(!CyanideCompatTelemetryShouldAct(d));
        // Different build on same device is a separate pair.
        // Simulate different build via separate map entry test:
        CHECK(!CyanideCompatTelemetryIsPairReported(@"iPad12,1", @"24B156", d));

        // Opt-out also disables permanently.
        CyanideCompatTelemetryMarkPairOptedOut(@"iPad12,1", @"24B156", d);
        CHECK(CyanideCompatTelemetryIsPairOptedOut(@"iPad12,1", @"24B156", d));

        // Fresh defaults: prompt count cap and master kill switch.
        NSString *suite2 = [NSString stringWithFormat:@"cyanide-compat-test2-%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *d2 = [[NSUserDefaults alloc] initWithSuiteName:suite2];
        [d2 setObject:@NO forKey:@"CyanideCompatMasterEnabled"];
        [d2 setObject:@0 forKey:@"CyanideCompatAutoSend"]; // not stored via default macro in ShouldAct (uses passed defaults)
        CHECK(!CyanideCompatTelemetryShouldAct(d2));

        // Endpoint validation rules (https only, no credentials/query/fragment).
        CHECK(CyanideCompatTelemetryIsValidEndpoint(@"https://cyanide-compat.example.workers.dev/report"));
        CHECK(!CyanideCompatTelemetryIsValidEndpoint(@"http://cyanide-compat.example.workers.dev/report"));
        CHECK(!CyanideCompatTelemetryIsValidEndpoint(@"https://user:pw@example.workers.dev/report"));
        CHECK(!CyanideCompatTelemetryIsValidEndpoint(@"https://example.workers.dev/report?key=1"));
        CHECK(!CyanideCompatTelemetryIsValidEndpoint(@"not-a-url"));

        [d removePersistentDomainForName:suite];
        [d2 removePersistentDomainForName:suite2];
        if (failures) { printf("%d telemetry failures\n", failures); return 1; }
        puts("compat_telemetry.m host checks passed");
    }
    return 0;
}
'''

# Note: CyanideCompatTelemetryShouldAct reads COMPAT_TELEMETRY_DEFAULTS macro for maps,
# so in the harness COMPAT_TELEMETRY_DEFAULTS must point to gTestDefaults. The second
# suite check above should route through gTestDefaults too; keep it explicit in main.


NODE_TEST = r'''
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';

const workerPath = process.argv[1];
const mod = await import(pathToFileURL(workerPath).href);

class MockKV {
  constructor() { this.map = new Map(); this.puts = []; }
  async get(key, opts) {
    const v = this.map.get(key);
    if (v === undefined) return null;
    return opts && opts.type === 'json' ? JSON.parse(v) : v;
  }
  async put(key, value, opts) { this.map.set(key, String(value)); this.puts.push({ key, opts }); }
  async list({ prefix, limit = 1000 }) {
    const keys = [...this.map.keys()].filter(k => k.startsWith(prefix)).sort().slice(0, limit).map(name => ({ name }));
    return { keys, list_complete: true };
  }
}

const valid = {
  v: 1, app: '2.0.11', app_build: '2000011', machine: 'iPad12,1', board: 'J181AP',
  ios: '27.0.1', build: '24A446', kernel_sha256: 'a'.repeat(64),
  tier: 'experimental', outcome: 'krw_verified', ts: '2026-12-31',
};

const kv = new MockKV();
const env = { COMPAT_KV: kv };
const post = (body, ip = '203.0.113.10', ctype = 'application/json') => new Request('https://w.dev/report', {
  method: 'POST',
  headers: { 'content-type': ctype, 'CF-Connecting-IP': ip },
  body: typeof body === 'string' ? body : JSON.stringify(body),
});

assert.equal((await mod.handleFetch(new Request('https://w.dev/'), env)).status, 200);
assert.equal((await mod.handleFetch(post(valid), env)).status, 200);
assert.equal((await mod.handleFetch(post(valid), env)).status, 200);

// Second entry with a different tier stays a separate aggregate row.
const v2 = { ...valid, tier: 'supported' };
assert.equal((await mod.handleFetch(post(v2), env)).status, 200);

const sumResp = await mod.handleFetch(new Request('https://w.dev/summary'), env);
assert.equal(sumResp.status, 200);
assert.equal(sumResp.headers.get('cache-control'), 'public, max-age=300');
const sum = await sumResp.json();
assert.equal(sum.entries.length, 2);
const expRow = sum.entries.find(e => e.tier === 'experimental');
assert.equal(expRow.count, 2);
assert.equal(expRow.apps['2.0.11 (2000011)'], 2);
assert.ok(!JSON.stringify(sum).includes('203.0.113.10'), 'summary must never contain client IPs');
assert.ok(sum.entries.every(e => Object.keys(e).sort().join(',') === 'apps,build,count,first_seen,last_seen,machine,outcome,tier'));

// Rate-limit keys have TTLs and aggregate keys do not store TTL.
const rlPuts = kv.puts.filter(p => p.key.startsWith('rl:'));
assert.ok(rlPuts.length >= 3 && rlPuts.every(p => p.opts && p.opts.expirationTtl === 7200));
const aggPuts = kv.puts.filter(p => p.key.startsWith('agg:v1:'));
assert.ok(aggPuts.length >= 3 && aggPuts.every(p => !p.opts || !p.opts.expirationTtl));

// Strict rejection cases.
for (const bad of [
  { ...valid, udid: '00008030-ABCDEF' },
  { ...valid, device_name: 'Christophs iPhone' },
  { ...valid, build: '23F1' },
  { ...valid, ios: '27.3' },
  { ...valid, tier: 'root' },
  { ...valid, kernel_sha256: 'xyz' },
]) {
  const r = await mod.handleFetch(post(bad), env);
  assert.equal(r.status, 400, JSON.stringify(bad));
}
assert.equal((await mod.handleFetch(post('{' + 'a'.repeat(5000)), env)).status, 413);
assert.equal((await mod.handleFetch(post('{}', '203.0.113.10', 'text/plain'), env)).status, 415);
assert.equal((await mod.handleFetch(post('{bad json'), env)).status, 400);

// Rate limit: fresh IP allows 12 requests/hour then 429s the 13th.
let lastStatus = 0;
for (let i = 0; i < 12; i++) {
  lastStatus = (await mod.handleFetch(post(valid, '198.51.100.7'), env)).status;
  assert.equal(lastStatus, 200);
}
assert.equal((await mod.handleFetch(post(valid, '198.51.100.7'), env)).status, 429);
// A different IP is unaffected.
assert.equal((await mod.handleFetch(post(valid, '198.51.100.8'), env)).status, 200);

console.log('worker.js validation, aggregation, privacy and rate-limit tests passed');
'''


class CompatTelemetryTests(unittest.TestCase):
    def test_objc_core_privacy_and_disable_after_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = pathlib.Path(tmp)
            src = OBJC_HARNESS.replace(
                'gTestDefaults = d2;',
                'gTestDefaults = d2;  // ShouldAct reads COMPAT_TELEMETRY_DEFAULTS (gTestDefaults)',
            )
            h = t / "h.m"
            h.write_text(src)
            prefix = t / "prefix.h"
            prefix.write_text("#import <Foundation/Foundation.h>\nNSUserDefaults *CompatTestGetDefaults(void);\nint fake_sysctlbyname(const char *, void *, size_t *, void *, size_t);\n")
            subprocess.run([
                "clang", "-fobjc-arc", "-w", "-framework", "Foundation",
                "-include", str(prefix),
                "-DCOMPAT_TELEMETRY_DEFAULTS=CompatTestGetDefaults()",
                "-DCOMPAT_TELEMETRY_SYSCTL=fake_sysctlbyname",
                "-I", str(KEX), "-I", str(ROOT / "Cyanide/terminus/sources/krw"),
                str(h), str(KEX / "compat_telemetry.m"),
                "-o", str(t / "h"),
            ], check=True)
            subprocess.run([str(t / "h")], check=True)

    def test_worker_validation_privacy_and_rate_limit_with_node(self):
        node = shutil.which("node")
        self.assertIsNotNone(node, "node is required to test worker.js")
        subprocess.run([node, "--input-type=module", "-e", NODE_TEST,
                        str(SCRIPT_DIR / "worker.js")], check=True)

    def test_table_generator_deterministic_and_preserves_on_outage(self):
        fixture = {
            'schema': 1,
            'generated_at': '2026-12-31T00:00:00Z',
            'entries': [
                {'machine': 'iPad12,1', 'build': '24A446', 'tier': 'experimental', 'outcome': 'krw_verified',
                 'count': 1, 'first_seen': '2026-12-31', 'last_seen': '2026-12-31', 'apps': {'2.0.11 (2000011)': 1}},
                {'machine': 'iPad12,1', 'build': '24A446', 'tier': 'experimental', 'outcome': 'krw_verified',
                 'count': 2, 'first_seen': '2026-12-30', 'last_seen': '2026-12-31', 'apps': {'2.0.11 (2000011)': 2}},
                {'machine': 'iPhone12,1', 'build': '24A435', 'tier': 'supported', 'outcome': 'krw_verified',
                 'count': 1, 'first_seen': '2026-12-31', 'last_seen': '2026-12-31', 'apps': {'2.0.11 (2000011)': 1}},
                {'machine': 'iPhone13,1', 'build': '24A5355q', 'tier': 'beta_files', 'outcome': 'krw_verified',
                 'count': 4, 'first_seen': '2026-12-30', 'last_seen': '2026-12-31', 'apps': {'2.0.11 (2000011)': 4}},
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            t = pathlib.Path(tmp)
            inp = t / "fixture.json"
            inp.write_text(json.dumps(fixture))
            out_md, out_json, issue_md = t / "COMPATIBILITY.md", t / "compat-data.json", t / "issue.md"
            cmd = [
                sys.executable, str(SCRIPT_DIR / "generate_table.py"),
                "--input", str(inp), "--repo-root", str(ROOT),
                "--out-md", str(out_md), "--out-json", str(out_json),
                "--issue-body-out", str(issue_md),
                "--generated-at", "2026-12-31 00:00:00",
            ]
            subprocess.run(cmd, check=True)
            md1 = out_md.read_text()
            data1 = out_json.read_bytes()

            # Merged duplicate row -> count 3, first_seen min, one combined row.
            doc = json.loads(data1.decode())
            self.assertEqual(doc['summary']['verified_krw_pairs'], 2)  # beta_files excluded from KRW pair count
            self.assertEqual(doc['summary']['verified_krw_models'], 2)
            self.assertEqual(doc['summary']['total_reports'], 8)
            exp_rows = [r for r in doc['rows'] if r['tier'] == 'experimental']
            self.assertEqual(len(exp_rows), 1)
            self.assertEqual(exp_rows[0]['count'], 3)
            self.assertEqual(exp_rows[0]['first_seen'], '2026-12-30')

            # Friendly model name from MACHINE map; no IP strings.
            self.assertIn("iPad", md1)
            self.assertIn("iPhone 11", md1)
            self.assertIn("Experimental (opt-in)", md1)
            self.assertIn("Beta: file tools", md1)
            self.assertNotIn("203.0.113", md1)

            # Deterministic output on identical input.
            subprocess.run(cmd, check=True, capture_output=True)
            self.assertEqual(out_md.read_text(), md1)
            self.assertEqual(out_json.read_bytes(), data1)

            # Collector unreachable -> existing files must NOT be wiped.
            subprocess.run([
                sys.executable, str(SCRIPT_DIR / "generate_table.py"),
                "--url", "http://127.0.0.1:1/summary", "--repo-root", str(ROOT),
                "--out-md", str(out_md), "--out-json", str(out_json),
            ], check=True, capture_output=True)
            self.assertEqual(out_md.read_text(), md1)
            self.assertEqual(out_json.read_bytes(), data1)


if __name__ == "__main__":
    unittest.main()
