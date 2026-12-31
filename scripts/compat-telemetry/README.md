# Cyanide compatibility telemetry

Opt-in, once-per-model+build compatibility reporting that runs **only after kernel R/W
is verified on device** (kernel Mach-O header magic `0x100000cfeedfacf` read back).

## On-device flow

1. `CyanideCompatTelemetryOnKernelRWVerified()` runs from `kernel_session.m` after
   verified kernel mapping. Skips helper processes, disallowed OS versions, and
   any model+build already reported or opted out on this device.
   - **Already-compatible check (no dialog, no telemetry):** before any prompt or
     auto-send it checks the public table (`compat-data.json` from GitHub `main`,
     fallback `beta-10-changes`) using a 16-hex pair fingerprint
     `SHA256("cyanide-compat-fp-v1:<machine>|<build>")[:16]` (checking both raw
     build and canonical `KRWOffsetsBuild` alias). Only **full-pass rows**
     (`full_count >= 1`, i.e. SpringBoard + RemoteCall verified, or
     `owner_confirmed` pins) confirm a combination — kernel-R/W-only rows do not.
     On a match, the fingerprint is added to the permanent compatible set
     (`CyanideCompatCompatibleFingerprints`) and telemetry is **permanently off
     for that fingerprint**: no dialog, no send, and future runs exit before any
     network call. Full-pass fingerprints from each fetched table are cached in
     `NSUserDefaults` so offline launches also stay silent.

## Outcome stages (kernel R/W vs SpringBoard + RemoteCall)

- `outcome: "krw_verified"` — reported when kernel R/W was verified but no
  SpringBoard RemoteCall session had completed by send time.
- `outcome: "springboard_rc_ok"` — reported when SpringBoard RemoteCall was
  verified working before the report was sent. `BuildPayload` is evaluated at
  send/tap time, so a user who taps **Send Once** after RemoteCall succeeded sends
  the full-pass outcome even if the prompt opened earlier.
- Success hooks live in clean core code (never edit UI controllers):
  - `Cyanide/TaskRop/RemoteCall.m` (`RemoteCallSession` init returning non-nil for
    `SpringBoard`, i.e. `init_remote_call` result 0), and
  - `Cyanide/terminus/sources/krw/duo_milestone.m` (`krw_duo_general_session_start*`
    returning `ready` for SpringBoard, plus `krw_duo_remotecall_getpid`,
    `krw_duo_remote_call`, `krw_duo_five_icon_demo` success).
- When a report with `outcome == "springboard_rc_ok"` is sent successfully (or
  opened via fallback), `MarkPairCompatible` locks that fingerprint permanently:
  stored in `CyanideCompatCompatibleFingerprints` and checked first in
  `ShouldAct` and `OnKernelRWVerified`. Kernel-R/W-only reports mark only that
  pair reported (existing reported-once rule).
2. Fetches `compat-telemetry.json` from GitHub (`main`, fallback `beta-10-changes`)
   at most every 12 hours: `{"enabled": bool, "endpoint": "https://<worker-base-url>"}`.
   - `enabled: false` is a global kill switch for all clients without shipping an IPA.
   - `endpoint` is the Cloudflare Worker **base URL** (e.g. `https://cyanide-compat-telemetry.<you>.workers.dev`).
3. After a short delay (~5 s total), shows one localized alert with `Send Once`,
   `Not now` (max 2 prompts), or `Never on this device` (permanent opt-out for that pair).
   - If `endpoint` is empty, `Send Once` opens a pre-filled GitHub issue labeled
     `compat-report` (zero external infrastructure required).
   - If `endpoint` is set, it sends a cryptographically signed report to the Worker.
4. Privacy allowlist (11 report fields, validated on device, Worker, and table generator):
   `v`, `app`, `app_build`, `machine`, `board`, `ios`, `build`, `kernel_sha256`,
   `tier`, `outcome`, `ts`. Never serial, UDID, device name, IP, tweak list or logs.
   Transport adds only signing `pubkey` + `sig` + `nonce` (+ optional App Attest `aa`).

## Signing & anti-forgery (no secrets in IPA)

- **No shared secret is embedded in the IPA.** Each install generates a P-256 key in
  the **Secure Enclave** (`SecKeyCreateRandomKey` with `kSecAttrTokenIDSecureEnclave`),
  non-exportable (persisted in Keychain by tag). Private key never enters kernel memory.
- `POST /challenge` returns `{nonce}` (10-minute expiry). **Uses zero KV writes**, so
  attackers cannot drain the daily KV write budget via challenge spam.
- Device signs `canonicalReportString(report) + "\n" + nonce` with ECDSA-SHA256 and
  sends raw 64-byte `r||s` signature + 65-byte X9.63 public key to `POST /report`.
- Worker verifies ECDSA **before any KV write**. Unsigned/garbage POSTs cost 0 KV writes.
- **Replay protection:** one-time nonces (`usednonce:` KV keys, TTL 11 min, written only
  after signature passes) plus nonce expiry window.
- **IP rate limits:** 4 reports/hour and 8 reports/day per IPv4 `/32` or **IPv6 `/64`**
  prefix (prevents IPv6 privacy-address rotation on one subnet). Raw IPs are never
  stored — only salted SHA-256 prefixes in TTL-expiring keys excluded from `/summary`.
- **Vote dedupe:** a signing key can vote at most once per `(machine, build)` (`vote:`
  keys with no expiry). Same key resubmitting gets `200 {ok:true, duplicate:true}`.
- **Allowlist & SHA:** Worker loads `compat-allowed-pairs.json` (cached 1h) and rejects
  pairs not in it and mismatched non-empty `kernel_sha256`. Table generator *also*
  enforces the repo's `compat-allowed-pairs.json` locally on every run and always takes
  `Run tier` from that file (ignoring client `tier`).

## Optional Apple App Attest (`attested_count`)

- Device dynamically loads DeviceCheck (`DCAppAttestService`); no extra link flag or
  shared secret. During prompt prewarm it requests a fresh `/challenge` nonce, calls
  `attestKey` with `clientDataHash = SHA256("cyanide-app-attest:" + nonce)`, and enrolls
  via `POST /attest`. `keyId` is saved in `NSUserDefaults` once verified.
- Worker verifies against the **pinned Apple App Attestation Root CA**:
  cert chain (`x5c` leaf ← intermediate ← pinned root, ECDSA P-384/P-256 via WebCrypto),
  nonce extension `OID 1.2.840.113635.100.8.2` = `SHA256(authData || clientDataHash)`,
  `SHA256(leafPubKey) == keyId == credentialId`, counter 0, AAGUID (`appattest` production
  or `appattestdevelop`), and `rpId` against `APP_ATTEST_APP_IDS`.
- Each report with an enrolled key includes `generateAssertion` over
  `clientDataHash = SHA256(canonical + "\n" + nonce)`. Worker verifies `authenticatorData`,
  `rpId` hash, monotonically increasing counter (`counter > stored`), and App Attest's
  ECDSA over `SHA256(authData || clientDataHash)` (verified with WebCrypto on `nonce`).
- Valid assertions increment `attested_count` (rendered in the **App Attest** column).
- **App Attest is optional:** failure, unsupported sideloading, or non-matching Team ID
  never drops a baseline-valid report — it simply stays in the unattested baseline.
  Set `CyanideCompatAppAttestDisable = YES` in NSUserDefaults to skip App Attest locally,
  or `CyanideCompatAutoSend = YES` to opt into silent send-once (default `NO`).

## Deploy steps (Cloudflare Workers Free plan — $0)

1. Install/auth Wrangler: `npx wrangler login`.
2. Create KV namespace:
   `npx wrangler kv namespace create COMPAT_KV` → copy the printed `id`.
3. Copy `wrangler.toml.example` → `wrangler.toml` in this folder and paste the KV `id`.
   Set `APP_ATTEST_APP_IDS` to your `TeamID.BundleID` values (comma-separated).
   Optional but recommended secret for non-reversible IP rate-limit hashes:
   `npx wrangler secret put RATE_SALT` (any random 32+ char string).
4. Deploy from this folder: `npx wrangler deploy`.
   Note: `worker.js` uses only standard WebCrypto + KV — no `nodejs_compat` needed.
5. In GitHub repo Settings → Secrets and variables → Actions → **Variables**:
   - `COMPAT_SUMMARY_URL` = `https://<your-worker>.workers.dev/summary`
   - Optional `COMPAT_ISSUE_NUMBER` = number of a pinned GitHub issue to keep updated.
6. Set `"endpoint": "https://<your-worker>.workers.dev"` in root `compat-telemetry.json`
   and push it to `main` (and ensure workflow + `compat-telemetry.json` are on `main` for
   the 30-min schedule and remote config fetch to run).

The GitHub Action uses only the built-in `GITHUB_TOKEN` to commit `COMPATIBILITY.md`
and `compat-data.json`, and `gh issue edit` if `COMPAT_ISSUE_NUMBER` is set. If fetching
`/summary` fails transiently, existing table files are left untouched.

## Maintenance

- Regenerate allowlist after changing device profiles or `terminus_backend.m` (run on macOS):
  `python3 scripts/compat-telemetry/gen_allowed_pairs.py` (`--check` verifies sync).
- Manual owner overrides via `compat-overrides.json` (repo root):
  - `"hide": ["iPhone12,1|24A446"]` — exclude a pair from the table.
  - `"confirm": ["iPhone12,1|24A446"]` — pin a pair into the table even with 0 reports
    (marked with `*` in Reports; pair must exist in `compat-allowed-pairs.json`).
- Free-tier budget notes: Worker 100k requests/day, KV 100k reads/day, 1,000 writes/day
  (≈5–7 KV puts per *new accepted vote*, 0 KV writes on `/challenge` and invalid signatures).
  Exceeding a daily free limit only pauses that operation until 00:00 UTC — it is never billed.
