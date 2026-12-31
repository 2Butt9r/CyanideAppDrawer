#!/usr/bin/env python3
"""Dock Recents: never leaves SpringBoard with more apps than its maximum, and
puts everything back."""
import plistlib
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1] / "Cyanide"
TWEAK = (ROOT / "tweaks/dock_recents.m").read_text()
SETTINGS = (ROOT / "SettingsViewController.m").read_text()
CATALOG = (ROOT / "installer/PackageCatalog.m").read_text()


class DockTests(unittest.TestCase):
    def test_against_a_stand_in_dock(self):
        with tempfile.TemporaryDirectory() as tmp:
            header = (ROOT / "tweaks/dock_recents.h").read_text()
            code = re.sub(r"^#import .*$", "", header + TWEAK, flags=re.M)
            (Path(tmp) / "dock_recents.inc").write_text("#include <stdbool.h>\n" + code)
            binary = Path(tmp) / "dock"
            subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-w", "-g", "-fsanitize=address,undefined",
                            "-framework", "Foundation", "-I", tmp, str(HERE / "dock_test.m"), "-o", str(binary)], check=True)
            done = subprocess.run([str(binary)], capture_output=True, text=True, timeout=100)
            self.assertEqual(done.returncode, 0, done.stdout[-1500:] + done.stderr[-3000:])


class AppTests(unittest.TestCase):
    def test_runs_after_the_ipad_dock(self):
        run = SETTINGS[SETTINGS.index("static void settings_run_actions_internal(BOOL pendingOnly, NSSet<NSString *> *requestedKeys, BOOL freshRequest)\n{"):]
        self.assertLess(run.index("floatingdock_apply_in_session()"), run.index("settings_apply_dockrecents(d)"))
        self.assertIn("if (runFloatingDock && [d boolForKey:kSettingsDockRecentsEnabled]", run)

    def test_registered(self):
        keys = SETTINGS[SETTINGS.index("static NSSet<NSString *> *settings_springboard_oneshot_keys(void)"):]
        self.assertIn("kSettingsDockRecentsEnabled", keys[:keys.index("return keys;")])
        self.assertIn('{ kSettingsDockRecentsEnabled, "Dock Recents", NULL, settings_stop_dockrecents_registered, NULL, NULL, NO, NO }', SETTINGS)
        for default in ("Enabled: @NO", "Count: @(DOCK_RECENTS_DEFAULT)", "ShowRecents: @YES", "ShowLibrary: @YES"):
            self.assertIn("kSettingsDockRecents" + default, SETTINGS)
        self.assertIn("dockRecents.settingsSection = kSecDockRecents;", CATALOG)

    def test_translated(self):
        package = CATALOG[CATALOG.index("com.darksword.dock-recents"):]
        texts = [re.search(k + r':@"((?:[^"\\]|\\.)*)"', package)[1].replace("\\n", "\n")
                 for k in ("name", "shortDescription", "longDescription")]
        texts.append(re.search(r'SectionDockRecents\) \{\n\s+return CyanideLocalized\(@"([^"]*)"', SETTINGS)[1])
        texts += ["Recent apps", "Show recent apps", "App Library button"]
        files = sorted(ROOT.glob("Localization-*.plist"))
        self.assertEqual(len(files), 15)
        for path in files:
            flat = path.read_text(encoding="utf-8")
            plistlib.loads(flat.encode())
            for text in texts:
                self.assertIn("<key>%s</key>" % text.replace("&", "&amp;"), flat, path.name)


if __name__ == "__main__":
    unittest.main()
