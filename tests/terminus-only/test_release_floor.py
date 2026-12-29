#!/usr/bin/env python3
"""Both release entry points reject lower OS targets before touching resources."""
import json
import os
import pathlib
import plistlib
import re
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
project = (ROOT / 'Cyanide.xcodeproj/project.pbxproj').read_text()
assert re.findall(r'IPHONEOS_DEPLOYMENT_TARGET = ([\d.]+);', project) == ['27.0'] * 9
assert project.count('INFOPLIST_KEY_CFBundleDisplayName = "Cyanide Terminus";') == 3
assert plistlib.loads((ROOT / 'Cyanide/Info.plist').read_bytes())['CFBundleDisplayName'] == 'Cyanide Terminus'
assert not (ROOT / 'vphone-assets/vphone_springboard_bridge.dylib').exists()
feed = json.loads((ROOT / 'source.json').read_text())
assert all(v['minOSVersion'] == '27.0' for a in feed['apps'] for v in a['versions'])
with tempfile.TemporaryDirectory() as tmp:
    t = pathlib.Path(tmp)
    # The real low-level script rejects invalid targets before changelog generation.
    (t/'scripts').mkdir()
    (t/'scripts/build.sh').write_bytes((ROOT/'scripts/build.sh').read_bytes())
    for target in ['16.0', '17.0', '18.7.1', '26.2', '26.9', 'bad', '27.bad', '-1']:
        result = subprocess.run(['bash', str(t/'scripts/build.sh')], env={**os.environ, 'IPHONEOS_DEPLOYMENT_TARGET':target}, capture_output=True, text=True)
        assert result.returncode and 'requires IPHONEOS_DEPLOYMENT_TARGET >= 27.0' in result.stderr, (target,result.stderr)
        assert not (t/'Cyanide/Changelog.plist').exists()
    # The root wrapper exports its default to the subordinate entry point.
    (t/'build.sh').write_bytes((ROOT/'build.sh').read_bytes())
    stub=t/'scripts/build.sh'; stub.write_text('#!/bin/bash\nprintf "%s" "$IPHONEOS_DEPLOYMENT_TARGET"\n'); stub.chmod(0o755)
    env={k:v for k,v in os.environ.items() if k!='IPHONEOS_DEPLOYMENT_TARGET'}
    assert subprocess.check_output(['bash',str(t/'build.sh')],env=env,text=True)=='27.0'
print('ok app and extension minima, display name, feed and build floor')
