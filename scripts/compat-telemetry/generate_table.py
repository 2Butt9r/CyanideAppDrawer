#!/usr/bin/env python3
"""Render the public GitHub compatibility table from Worker /summary output.

Stdlib-only and cross-platform: runs on GitHub Actions ubuntu-latest without
compiling any Apple frameworks. Optionally enriches with profile status from
tools/terminus/device_profiles/*.json and MACHINE names parsed via AST from
tools/terminus/gen_support_matrix.py (never executed).
"""
import argparse
import ast
import json
import pathlib
import re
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


def natural_machine_key(m):
    mt = re.match(r'^(iPhone|iPad)(\d+),(\d+)$', m or '')
    if mt:
        return (0 if mt.group(1) == 'iPhone' else 1, int(mt.group(2)), int(mt.group(3)), m)
    return (2, 0, 0, m or '')


def merge_entries(summary_doc):
    """Merge Worker entries defensively by (machine, build, tier, outcome)."""
    merged = {}
    for e in (summary_doc or {}).get('entries', []):
        m, b, tier = e.get('machine'), e.get('build'), e.get('tier')
        outcome = e.get('outcome', 'krw_verified')
        if not (isinstance(m, str) and isinstance(b, str) and tier in TIER_LABELS):
            continue
        key = (m, b, tier, outcome)
        dst = merged.setdefault(key, {
            'machine': m, 'build': b, 'tier': tier, 'outcome': outcome,
            'count': 0, 'first_seen': e.get('first_seen') or '', 'last_seen': e.get('last_seen') or '',
            'apps': {},
        })
        dst['count'] += int(e.get('count') or 0)
        for field, cmp in (('first_seen', min), ('last_seen', max)):
            val = e.get(field) or ''
            if val:
                dst[field] = val if not dst[field] else cmp(dst[field], val)
        for ak, av in (e.get('apps') or {}).items():
            if isinstance(ak, str) and isinstance(av, (int, float)):
                dst['apps'][ak] = dst['apps'].get(ak, 0) + int(av)
    rows = sorted(merged.values(), key=lambda r: (
        natural_machine_key(r['machine']), r['build'], TIER_ORDER.get(r['tier'], 9)))
    return rows


def render(summary_doc, repo_root, generated_at):
    machine_names = load_machine_names(repo_root)
    prof_flags = load_profile_runtime_flags(repo_root)
    rows = merge_entries(summary_doc)
    total_reports = sum(r['count'] for r in rows)
    krw_pairs = {(r['machine'], r['build']) for r in rows if r['tier'] in ('supported', 'experimental')}
    krw_models = {r['machine'] for r in rows if r['tier'] in ('supported', 'experimental')}

    lines = [
        '# Cyanide Terminus — Verified Compatibility Table',
        '',
        '<!-- Generated automatically by .github/workflows/compat-telemetry-table.yml from opt-in compatibility telemetry. Do not edit by hand. -->',
        '',
        'Each row below has at least one **opt-in report from a real device that passed the kernel R/W check** (kernel Mach-O header magic read back successfully). Devices report at most once per model and iOS build and then turn reporting off for that build locally. Reports contain no serial number, UDID, device name or IP address.',
        '',
        '## Summary',
        '',
        f'- **Device / build pairs with verified kernel R/W:** {len(krw_pairs)}',
        f'- **Distinct device models with verified kernel R/W:** {len(krw_models)}',
        f'- **Total verified reports received:** {total_reports} (number of reports, not a unique-device counter)',
        f'- **Last generated (UTC):** {generated_at}',
        '',
        '## Verified working on hardware',
        '',
    ]
    if rows:
        lines += [
            '| Model | Identifier | iOS build | Run tier | Reports | First reported | Last reported | App versions | Marked validated in profiles |',
            '| --- | --- | --- | --- | ---: | --- | --- | --- | --- |',
        ]
        for r in rows:
            name = machine_names.get(r['machine'], r['machine'])
            apps = ', '.join(sorted(r['apps'].keys())) or '—'
            flags = prof_flags.get((r['machine'], r['build']))
            flag_str = 'yes' if flags else ('no' if flags is not None else 'not in static profiles')
            lines.append(
                f"| {name} | `{r['machine']}` | `{r['build']}` | {TIER_LABELS[r['tier']]} | {r['count']} | {r['first_seen'] or '—'} | {r['last_seen'] or '—'} | {apps} | {flag_str} |"
            )
    else:
        lines.append('_No verified telemetry reports have been collected yet._')

    body_md = '\n'.join(lines) + '\n'
    # Compact issue body for an optional pinned GitHub issue.
    issue_lines = [l for l in lines if not l.startswith('<!--') and l != '# Cyanide Terminus — Verified Compatibility Table']
    issue_md = ('## Verified compatibility (from on-device opt-in reports)\n\n' +
                '\n'.join(issue_lines).replace('## Summary\n\n', '').replace('## Verified working on hardware\n\n', '') +
                '\n')
    data_doc = {
        'schema': 1,
        'generated_at': generated_at,
        'summary': {
            'verified_krw_pairs': len(krw_pairs),
            'verified_krw_models': len(krw_models),
            'total_reports': total_reports,
        },
        'rows': rows,
    }
    return body_md, issue_md, data_doc


def fetch_summary(url, timeout=20):
    req = urllib.request.Request(url, headers={'User-Agent': 'CyanideCompatTableBot/1.0'})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode('utf-8'))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--url', default='', help='Worker /summary URL (or COMPAT_SUMMARY_URL env via workflow)')
    ap.add_argument('--input', default='', help='Local JSON summary file for offline/test runs')
    ap.add_argument('--repo-root', default='.')
    ap.add_argument('--out-md', default=None, help='Override COMPATIBILITY.md path')
    ap.add_argument('--out-json', default=None, help='Override compat-data.json path')
    ap.add_argument('--issue-body-out', default='', help='Optional file to write GitHub issue body')
    ap.add_argument('--generated-at', default=None, help='Fixed timestamp for tests')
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
            # Keep existing COMPATIBILITY.md if we cannot fetch; never wipe good data on a transient outage.
            if out_md.exists() and out_json.exists():
                print('kept existing COMPATIBILITY.md and compat-data.json on fetch failure')
                return 0
    else:
        # Endpoint not configured yet: render from empty set only if missing or explicitly offline.
        if out_md.exists() and out_json.exists():
            print('COMPAT_SUMMARY_URL not set; keeping existing files')
            return 0

    md, issue_md, data_doc = render(summary or {'entries': []}, repo_root, generated_at)
    out_md.write_text(md)
    out_json.write_text(json.dumps(data_doc, indent=2, sort_keys=True) + '\n')
    if args.issue_body_out:
        pathlib.Path(args.issue_body_out).write_text(issue_md)
    print(f'wrote {out_md} and {out_json}: {data_doc["summary"]}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
