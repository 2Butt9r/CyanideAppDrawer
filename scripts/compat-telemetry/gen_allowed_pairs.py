#!/usr/bin/env python3
"""Build compat-allowed-pairs.json from the real Terminus allowlist gates.

Reuses tools/terminus/gen_support_matrix.py's compiled allowlist harness so
tier labels (supported / experimental / beta_files) match SUPPORT-MATRIX.md
exactly. Run on macOS when device profiles or terminus_backend.m change:

    python3 scripts/compat-telemetry/gen_allowed_pairs.py [--check]

The output JSON is pure data, so generate_table.py and the Cloudflare Worker
can enforce it on Ubuntu Workers/GitHub runners without compiling ObjC.
"""
import argparse
import importlib.util
import json
import pathlib
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / 'compat-allowed-pairs.json'

TIER_BY_STATE = {
    'Supported': 'supported',
    'Experimental': 'experimental',
    'Beta: file tools': 'beta_files',
}


def build_pairs():
    spec = importlib.util.spec_from_file_location(
        'gen_support_matrix', ROOT / 'tools/terminus/gen_support_matrix.py')
    gsm = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gsm)
    rows = gsm.load()
    with tempfile.TemporaryDirectory() as tmp:
        exe = gsm.build_harness(tmp)
        pairs = {}
        for r in rows:
            state = gsm.classify(exe, r)
            tier = TIER_BY_STATE.get(state)
            if not tier:
                continue  # Blocked pairs never enter the verified telemetry allowlist.
            key = f"{r['machine']}|{r['build']}"
            entry = {'tier': tier, 'sha256': (r['sha'] or '').lower()}
            if key in pairs and pairs[key] != entry:
                raise SystemExit(f'conflicting duplicate pair {key}')
            pairs[key] = entry
    ordered = {k: pairs[k] for k in sorted(pairs)}
    return {'version': 1, 'pairs': ordered}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--check', action='store_true')
    args = ap.parse_args()
    doc = build_pairs()
    text = json.dumps(doc, indent=2, sort_keys=True) + '\n'
    if args.check:
        if not OUT.exists() or OUT.read_text() != text:
            print('compat-allowed-pairs.json is out of date; run gen_allowed_pairs.py', file=sys.stderr)
            return 1
        print(f'PASS: compat-allowed-pairs.json matches gates ({len(doc["pairs"])} pairs)')
        return 0
    OUT.write_text(text)
    counts = {}
    for v in doc['pairs'].values():
        counts[v['tier']] = counts.get(v['tier'], 0) + 1
    print(f'wrote {OUT}: {len(doc["pairs"])} pairs {counts}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
