#!/usr/bin/env python3
"""Render the public GitHub compatibility table from Worker /summary output.

Stdlib-only and cross-platform: runs on GitHub Actions ubuntu-latest without
compiling any Apple frameworks. Enforces compat-allowed-pairs.json (generated on
macOS by gen_allowed_pairs.py from the exact terminus_backend.m allowlist gates):
- Run tier is ALWAYS taken from the repo allowlist, never from client input.
- Pairs outside the allowlist never appear in the verified table and never
  inflate verified_krw_pairs; they are only counted in a summary number.
- compat-overrides.json lets the repo owner confirm, hide, or annotate rows via
  a normal GitHub commit.
"""
import argparse
import ast
import hashlib
import json
import pathlib
import sys
import urllib.request

TIER_LABELS = {
    'supported': 'Supported (allowlist)',
    'experimental': 'Experimental (opt-in)',
    'beta_files': 'Beta: file tools',
}
TIER_ORDER = {'supported': 0, 'experimental': 1, 'beta_files': 2}


def load_machine_names(repo_root):
    p = pathlib.Path(repo_root) / 'tools/terminus/gen_support_matrix.py'
    if not p.is_file():
        return {}
    tree = ast.parse(p.read_text())
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MACHINE' for t in node.targets):
            try:
                return ast.literal_eval(node.value)
            except Exception:
                return {}
    return {}


def load_profile_runtime_flags(repo_root):
    out = {}
    pdir = pathlib.Path(repo_root) / 'tools/terminus/device_profiles'
    if not pdir.is_dir():
        return out
    for p in pdir.glob('*.json'):
        if p.name == 'allproc-anchors.json':
            continue
        try:
            d = json.loads(p.read_text())
        except Exception:
            continue
        if d.get('machine') and d.get('build'):
            out[(d['machine'], d['build'])] = bool(d.get('runtime_validated'))
    return out


def load_allowed_pairs(repo_root, override_path=''):
    p = pathlib.Path(override_path) if override_path else pathlib.Path(repo_root) / 'compat-allowed-pairs.json'
    if not p.is_file():
        print(f'warning: allowlist file missing: {p}', file=sys.stderr)
        return {}
    d = json.loads(p.read_text())
    pairs = d.get('pairs', {}) if isinstance(d, dict) else {}
    return pairs if isinstance(pairs, dict) else {}


def load_overrides(repo_root, override_path=''):
    p = pathlib.Path(override_path) if override_path else pathlib.Path(repo_root) / 'compat-overrides.json'
    if not p.is_file():
        return {'confirm': set(), 'hide': set()}
    d = json.loads(p.read_text())
    return {
        'confirm': set(x for x in d.get('confirm', []) if isinstance(x, str)),
        'hide': set(x for x in d.get('hide', []) if isinstance(x, str)),
    }


def pair_fingerprint(machine, build):
    """16-hex fingerprint matching ObjC and worker.js exactly."""
    raw = f'cyanide-compat-fp-v1:{machine}|{build}'.encode('utf-8')
    return hashlib.sha256(raw).hexdigest()[:16]


def natural_machine_key(m):
    mt = __import__('re').match(r'^(iPhone|iPad)(\d+),(\d+)$', m or '')
    if mt:
        return (0 if mt.group(1) == 'iPhone' else 1, int(mt.group(2)), int(mt.group(3)), m)
    return (2, 0, 0, m or '')


def merge_entries(summary_doc, allow_pairs, overrides):
    """Merge summary entries by (machine, build), enforcing allowlist & overrides.

    Returns (rows, stats_dict). Client-supplied `tier` is ignored for table rows;
    tier comes from compat-allowed-pairs.json (or maintainer confirm override).
    """
    merged = {}
    for e in (summary_doc or {}).get('entries', []):
        if not isinstance(e, dict):
            continue
        m, b = e.get('machine'), e.get('build')
        if not (isinstance(m, str) and isinstance(b, str)):
            continue
        if not (m.startswith('iPhone') or m.startswith('iPad')) or '|' in m or '|' in b:
            continue
        key = (m, b)
        dst = merged.setdefault(key, {
            'machine': m, 'build': b,
            'count': 0, 'full_count': 0, 'attested_count': 0,
            'first_seen': '', 'last_seen': '', 'apps': {},
        })
        dst['count'] += max(0, int(e.get('count') or 0))
        dst['full_count'] += max(0, int(e.get('full_count') or 0))
        dst['attested_count'] += max(0, int(e.get('attested_count') or 0))
        for field, cmp in (('first_seen', min), ('last_seen', max)):
            val = e.get(field) or ''
            if isinstance(val, str) and len(val) == 10 and val[:4].isdigit():
                dst[field] = val if not dst[field] else cmp(dst[field], val)
        apps = e.get('apps') or {}
        if isinstance(apps, dict):
            for ak, av in apps.items():
                if isinstance(ak, str) and '|' not in ak and len(ak) <= 40 and isinstance(av, (int, float)):
                    dst['apps'][ak] = dst['apps'].get(ak, 0) + max(0, int(av))

    confirm = overrides['confirm']
    hide = overrides['hide']
    rows = []
    unmatched_pairs = 0
    unmatched_reports = 0
    hidden_pairs = 0

    for m, b in sorted(merged.keys()):
        pk = f'{m}|{b}'
        if pk in hide:
            hidden_pairs += 1
            continue
        allow_entry = allow_pairs.get(pk)
        if not allow_entry and pk not in confirm:
            unmatched_pairs += 1
            unmatched_reports += merged[(m, b)]['count']
            continue
        r = merged[(m, b)]
        r['tier'] = (allow_entry or {}).get('tier') if allow_entry else 'supported'
        if r['tier'] not in TIER_LABELS:
            r['tier'] = 'supported'
        r['owner_confirmed'] = pk in confirm
        r['full_count'] = min(r['full_count'], r['count'])
        r['krw_only_count'] = max(0, r['count'] - r['full_count'])
        r['apps'] = {k: v for k, v in sorted(r['apps'].items())[:12]}
        rows.append(r)

    # Owner-confirmed pairs that have no telemetry entries yet.
    seen_keys = {(r['machine'], r['build']) for r in rows}
    for pk in sorted(confirm - hide):
        if pk in seen_keys or pk not in allow_pairs:
            continue
        m, b = pk.split('|', 1)
        rows.append({
            'machine': m, 'build': b,
            'tier': allow_pairs[pk]['tier'] if allow_pairs[pk]['tier'] in TIER_LABELS else 'supported',
            'count': 0, 'full_count': 0, 'krw_only_count': 0, 'attested_count': 0,
            'first_seen': '', 'last_seen': '', 'apps': {}, 'owner_confirmed': True,
        })

    rows.sort(key=lambda r: (TIER_ORDER.get(r['tier'], 9), natural_machine_key(r['machine']), r['build']))
    stats = {
        'unmatched_pairs': unmatched_pairs,
        'unmatched_reports': unmatched_reports,
        'hidden_pairs': hidden_pairs,
    }
    return rows, stats


def render(summary_doc, repo_root, generated_at, allowlist_path='', overrides_path=''):
    machine_names = load_machine_names(repo_root)
    prof_flags = load_profile_runtime_flags(repo_root)
    allow_pairs = load_allowed_pairs(repo_root, allowlist_path)
    overrides = load_overrides(repo_root, overrides_path)
    rows, stats = merge_entries(summary_doc, allow_pairs, overrides)

    total_reports = sum(r['count'] for r in rows)
    total_attested = sum(r['attested_count'] for r in rows)
    krw_rows = [r for r in rows if r['tier'] in ('supported', 'experimental')]
    full_rows = [r for r in krw_rows if r['full_count'] > 0 or r['owner_confirmed']]
    krw_only_rows = [r for r in krw_rows if r not in full_rows]
    file_rows = [r for r in rows if r['tier'] == 'beta_files']
    full_models = {r['machine'] for r in full_rows}
    all_krw_pairs = {(r['machine'], r['build']) for r in krw_rows}
    all_krw_models = {r['machine'] for r in krw_rows}

    lines = [
        '# Cyanide Terminus — Verified Compatibility Table',
        '',
        '<!-- Generated automatically by .github/workflows/compat-telemetry-table.yml from opt-in compatibility telemetry. Do not edit by hand. -->',
        '',
        'Each row comes from **opt-in reports from devices that verified kernel R/W on hardware** (kernel Mach-O header magic read back successfully). Reports distinguish **kernel R/W only** from **SpringBoard + RemoteCall verified** (`outcome`: `krw_verified` vs `springboard_rc_ok`). Once a combination is confirmed for SpringBoard + RemoteCall (or marked compatible locally), devices with that combination stop collecting telemetry and show no dialog for that fingerprint.',
        '',
        '**Privacy & signing:** non-exportable per-install P-256 key (Secure Enclave) signs each report. Payloads contain only model, board, iOS version/build, kernel hash, run tier, outcome stage and date — never serial number, UDID, device name or logs. Once reported, a device reports at most once for that model and iOS build.',
        '',
        '**Abuse controls:** server-side ECDSA verification before any storage write, 10-minute one-time challenges, rate limits per IPv4 `/32` and IPv6 `/64` (4/hour, 8/day), one vote per signing key per model+build, and mandatory allowlist filtering against `compat-allowed-pairs.json`. Run tier is always read from our repo allowlist, never taken from client input.',
        '',
        '## Summary',
        '',
        f'- **Fully compatible pairs (kernel R/W + SpringBoard + RemoteCall verified):** {len(full_rows)} across {len(full_models)} device models',
        f'- **Kernel R/W-only pairs (SpringBoard + RemoteCall not yet proven on hardware):** {len(krw_only_rows)}',
        f'- **All supported/experimental pairs with verified kernel R/W:** {len(all_krw_pairs)} across {len(all_krw_models)} device models',
        f'- **File-tools-only pairs (Beta tier) with verified kernel R/W:** {len(file_rows)}',
        f'- **Total independent key-signed reports:** {total_reports} (full-pass reports: {sum(r["full_count"] for r in rows)})',
        f'- **Reports additionally verified by Apple App Attest:** {total_attested}',
        f'- **Allowlist-filtered pairs excluded:** {stats["unmatched_pairs"]} (not in our shipped allowlist; not counted above)',
        f'- **Last generated (UTC):** {generated_at}',
        '',
        'Columns: **Full-pass reports** counts reports that verified SpringBoard + RemoteCall; **Reports** counts total reports for that pair; **App Attest** counts how many also passed Apple App Attest hardware attestation (`—` does not mean fake, as ad-hoc/sideloaded builds may use baseline signatures only). A `*` marks a pair pinned via maintainer override in `compat-overrides.json`.',
        '',
        '## Compatibility by verification stage',
        '',
    ]

    def render_table(subset):
        out = [
            '| Model | Identifier | iOS build | Run tier | Full-pass reports | Reports | App Attest | First reported | Last reported | App versions | Marked validated in profiles |',
            '| --- | --- | --- | --- | ---: | ---: | ---: | --- | --- | --- | --- |',
        ]
        for r in subset:
            name = machine_names.get(r['machine'], r['machine'])
            apps = ', '.join(sorted(r['apps'].keys())) or '—'
            flags = prof_flags.get((r['machine'], r['build']))
            flag_str = 'yes' if flags else ('no' if flags is not None else 'not in static profiles')
            full_str = f"{r['full_count']}*" if r['owner_confirmed'] and r['full_count'] == 0 else str(r['full_count'])
            att_str = str(r['attested_count']) if r['attested_count'] else '—'
            out.append(
                f"| {name} | `{r['machine']}` | `{r['build']}` | {TIER_LABELS[r['tier']]} | {full_str} | {r['count']} | {att_str} | {r['first_seen'] or '—'} | {r['last_seen'] or '—'} | {apps} | {flag_str} |"
            )
        return out

    if rows:
        if full_rows:
            lines.append('### Fully compatible — SpringBoard + RemoteCall verified')
            lines.append('')
            lines += render_table(full_rows)
            lines.append('')
        if krw_only_rows:
            lines.append('### Kernel R/W verified only — SpringBoard + RemoteCall not yet reported')
            lines.append('')
            lines += render_table(krw_only_rows)
            lines.append('')
        if file_rows:
            lines.append('### File-tools-only builds (Beta tier) — kernel R/W verified')
            lines.append('')
            lines += render_table(file_rows)
            lines.append('')
    else:
        lines.append('_No verified telemetry reports have been collected yet._')
        lines.append('')

    body_md = '\n'.join(lines)
    issue_lines = [l for l in lines if not l.startswith('<!--') and l != '# Cyanide Terminus — Verified Compatibility Table']
    issue_md = '## Verified compatibility (from on-device opt-in reports)\n\n' + '\n'.join(issue_lines)
    json_rows = []
    for r in rows:
        jr = dict(r)
        jr['fingerprint'] = pair_fingerprint(r['machine'], r['build'])
        json_rows.append(jr)
    data_doc = {
        'schema': 2,
        'generated_at': generated_at,
        'summary': {
            'full_pass_pairs': len(full_rows),
            'full_pass_models': len(full_models),
            'krw_only_pairs': len(krw_only_rows),
            'verified_krw_pairs': len(all_krw_pairs),
            'verified_krw_models': len(all_krw_models),
            'beta_files_pairs': len(file_rows),
            'total_reports': total_reports,
            'attested_reports': total_attested,
            'unmatched_pairs_filtered': stats['unmatched_pairs'],
            'hidden_pairs': stats['hidden_pairs'],
        },
        'rows': json_rows,
    }
    return body_md, issue_md, data_doc


def fetch_summary(url, timeout=20):
    req = urllib.request.Request(url, headers={'User-Agent': 'CyanideCompatTableBot/2.0'})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode('utf-8'))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--url', default='')
    ap.add_argument('--input', default='', help='Local JSON summary file for offline/test runs')
    ap.add_argument('--repo-root', default='.')
    ap.add_argument('--out-md', default=None)
    ap.add_argument('--out-json', default=None)
    ap.add_argument('--allowlist', default='', help='Override compat-allowed-pairs.json path')
    ap.add_argument('--overrides', default='', help='Override compat-overrides.json path')
    ap.add_argument('--issue-body-out', default='')
    ap.add_argument('--generated-at', default=None)
    args = ap.parse_args()

    repo_root = pathlib.Path(args.repo_root)
    out_md = pathlib.Path(args.out_md) if args.out_md else repo_root / 'COMPATIBILITY.md'
    out_json = pathlib.Path(args.out_json) if args.out_json else repo_root / 'compat-data.json'
    generated_at = args.generated_at or __import__('datetime').datetime.now(__import__('datetime').timezone.utc).strftime('%Y-%m-%d %H:%M:%S')

    summary = None
    if args.input:
        summary = json.loads(pathlib.Path(args.input).read_text())
    elif args.url:
        try:
            summary = fetch_summary(args.url)
        except Exception as e:
            print(f'warning: could not fetch {args.url}: {e}', file=sys.stderr)
            if out_md.exists() and out_json.exists():
                print('kept existing COMPATIBILITY.md and compat-data.json on fetch failure')
                return 0
    else:
        if out_md.exists() and out_json.exists():
            print('COMPAT_SUMMARY_URL not set; keeping existing files')
            return 0

    md, issue_md, data_doc = render(summary or {'entries': []}, repo_root, generated_at,
                                    args.allowlist, args.overrides)
    out_md.write_text(md)
    out_json.write_text(json.dumps(data_doc, indent=2, sort_keys=True) + '\n')
    if args.issue_body_out:
        pathlib.Path(args.issue_body_out).write_text(issue_md)
    print(f'wrote {out_md} and {out_json}: {data_doc["summary"]}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
