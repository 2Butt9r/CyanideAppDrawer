# Anonymous compatibility telemetry (once per device/build)

Devices send an opt-in report **only after kernel R/W is verified** (the kernel Mach-O header magic `0x100000cfeedfacf` is read back in `kernel_session.m`). Once a report for that model + build succeeds (HTTP 2xx from the collector, or GitHub issue opened / share completed), the pair is stored in a local reported-set and **telemetry turns itself off for that build on that device** (`CyanideCompatReportedPairs` in `NSUserDefaults`).

Payload allowlist (11 fields): `v, app, app_build, machine, board, ios, build, kernel_sha256, tier, outcome, ts`. Never serial, UDID, device name, MAC/IP, tweak list or log contents. `ts` is only `YYYY-MM-DD`; the server sets `first_seen`/`last_seen` from its own clock.

## How the table on GitHub is produced (no token in the app, no token in the Worker)

1. **Cloudflare Worker + KV** (`worker.js`) validates reports, rate-limits 12 reports/hour per salted IP hash (TTL keys, never exported), and aggregates counts per `(machine, build, tier, outcome)` in KV. `GET /summary` serves only aggregated counters — public read, no secrets.
2. **GitHub Action** (`.github/workflows/compat-telemetry-table.yml`) runs every 30 min (and on push to these scripts), fetches `COMPAT_SUMMARY_URL`, and commits `COMPATIBILITY.md` + `compat-data.json`. Optionally updates a pinned GitHub issue (`COMPAT_ISSUE_NUMBER`).

## Deploy steps (needs a free Cloudflare account + wrangler CLI)

Run these in `scripts/compat-telemetry/`:

```bash
npx wrangler kv namespace create COMPAT_KV
cp wrangler.toml.example wrangler.toml
# Edit wrangler.toml and paste the printed namespace "id" into id = "..."
npx wrangler deploy
```

Wrangler prints your Worker URL, e.g. `https://cyanide-compat-telemetry.<you>.workers.dev`.
Verify: `curl https://<worker-url>/` → `{"ok":true,...}`. Also add `wrangler.toml` (and `.wrangler/`) to local ignore — do not commit account details.

Then wire it into GitHub + the app:

1. **Repo variables (Settings → Secrets and variables → Actions → Variables):**
   - `COMPAT_SUMMARY_URL` = `https://<worker-url>/summary`
   - Optional: `COMPAT_ISSUE_NUMBER` = number of a pinned GitHub issue whose body should show the live table.
2. **Remote config for devices** (`compat-telemetry.json` at repo root):
   - Set `"endpoint": "https://<worker-url>/report"` and commit it on `main` (devices also check `beta-10-changes`).
   - Set `"enabled": false` at any time to remotely stop all telemetry prompts and uploads (global kill switch, cached for max 12 hours).
3. Run the workflow once via **Actions → Compatibility telemetry table → Run workflow** (or push a change under `scripts/compat-telemetry/`).

## In-app behavior knobs (`NSUserDefaults`)

- `CyanideCompatAutoSend` (bool, default `NO`): if set `YES` (by a user/plist), opted-in devices send silently once without an alert. Default is an explicit **Send Once** alert.
- `CyanideCompatEndpointOverride` (string URL): local override for testing a collector URL without rebuilding.
- Pair keys stored: `CyanideCompatReportedPairs` (`"iPhone12,1|24A446": true`), `CyanideCompatOptOutPairs` (`Never on this device`), prompt count capped at 2 (`Not now`).
