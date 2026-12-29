#!/usr/bin/env python3
"""App Decrypt on iOS 27: bundle access from Terminus root tokens.

The listing lives under /var/containers/Bundle/Application, outside hotd0g's
mobile-folder roots. JIT and 3-App Limit already ask Terminus for root sandbox
tokens before listing there; App Decrypt now does the same and then runs the
decrypt inside the normal SpringBoard session. It stays gated where there is no
Duo SpringBoard session (A13 and the file-tools-only beta builds).
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"


def body(text, signature):
    start = text.index("\n" + signature)
    return text[start:text.index("\n}\n", start) + len("\n}\n")]


class AppDecryptGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.avail = (CY / "ios27_availability.m").read_text()
        cls.lara = (CY / "LaraViewController.m").read_text()
        cls.gates = (CY / "ios27_availability.h").read_text()

    def test_gate_is_not_unconditional(self):
        fn = body(self.avail, "NSString *ios27_unavailable_tool(NSString *tool)")
        self.assertNotIn("lara(LaraToolDecrypt):", fn)
        self.assertIn("LaraToolDecrypt", fn)
        self.assertIn("!TerminusDuoRemoteCallSupported()", fn)
        self.assertIn("return kProcessA13;", fn)

    def test_listing_uses_terminus_root_tokens(self):
        fn = body(self.lara, "- (void)listJITApps")
        branch = fn.index("self.tool == LaraToolDecrypt")
        self.assertLess(branch, fn.index("settings_kernel_file_tool_async"))
        self.assertLess(branch, fn.index("settings_unlock_filesystem_async"))
        self.assertIn("terminus_sbx_escape(&sbxErr)", fn[:fn.index("settings_unlock_filesystem_async")])
        self.assertIn("app_decrypt_store_apps()", fn)
        self.assertIn('isDecrypt ? @"App Decrypt"', fn)
        self.assertIn('@"No App Store apps found."', fn)

    def test_decrypt_still_runs_in_the_springboard_session(self):
        fn = body(self.lara, "- (void)decrypt:(NSDictionary *)app customBundleID:(NSString *)customBundleID")
        self.assertIn('settings_springboard_tool_async("App Decrypt"', fn)
        self.assertIn("app_decrypt_make_ipa(app, YES, customBundleID, progress, &error)", fn)


if __name__ == "__main__":
    unittest.main()
