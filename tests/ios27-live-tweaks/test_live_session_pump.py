#!/usr/bin/env python3
"""Live tweaks keep the Duo SpringBoard session's main run loop alive.

The Duo session traps SpringBoard's main thread while it waits for commands.
A live tweak is minimized while it calls into SpringBoard, so the session has
to give that thread back in short slices between commands. Without it the
watchdog release is the only time SpringBoard's run loop runs. Only a local
Duo session on a target that can run the loop on request may offer them.
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"


def body(text, signature):
    start = text.index("\n" + signature)
    return text[start:text.index("\n}\n", start) + len("\n}\n")]


class LiveSessionPumpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.avail = (CY / "ios27_availability.m").read_text()
        cls.avail_h = (CY / "ios27_availability.h").read_text()
        cls.duo = (CY / "terminus/sources/krw/duo_milestone.m").read_text()
        cls.duo_h = (CY / "terminus/sources/krw/duo_milestone.h").read_text()
        cls.rc = (CY / "TaskRop/RemoteCall.m").read_text()
        cls.rc_h = (CY / "TaskRop/RemoteCall.h").read_text()
        cls.selftest = (CY / "kexploit/terminus_duo_selftest.m").read_text()
        cls.selftest_h = (CY / "kexploit/terminus_duo_selftest.h").read_text()
        cls.settings = (CY / "SettingsViewController.m").read_text()
        cls.settings_h = (CY / "SettingsViewController.h").read_text()
        cls.appdelegate = (CY / "AppDelegate.m").read_text()
        cls.scenedelegate = (CY / "SceneDelegate.m").read_text()

    def test_live_keys_are_open_only_with_a_pumpable_local_session(self):
        fn = body(self.avail, "NSString *ios27_unavailable_key(NSString *enabledKey)")
        self.assertIn("if (!TerminusDuoLiveSessionSupported())", fn)
        for key in (
            "kSettingsStatBarEnabled",
            "kSettingsNSBarEnabled",
            "kSettingsNiceBarLiteEnabled",
            "kSettingsAxonLiteEnabled",
            "kSettingsGravityLiteEnabled",
            "kSettingsThemerEnabled",
            "kSettingsSnowBoardLiteEnabled",
            "kSettingsLiveWPEnabled",
            "kSettingsStageStripEnabled",
            "kSettingsQuickLoaderEnabled",
            "kSettingsRepoTweaksEnabled",
        ):
            self.assertIn(key, fn)
        self.assertLess(fn.index("if (!TerminusDuoLiveSessionSupported())"),
                        fn.index("map[key] = kLive"))
        self.assertIn("TerminusDuoLiveSessionSupported", self.avail)

    def test_capability_requires_a_local_duo_session_that_can_pump(self):
        self.assertIn("BOOL TerminusDuoLiveSessionSupported(void);", self.selftest_h)
        fn = body(self.selftest, "BOOL TerminusDuoLiveSessionSupported(void)")
        self.assertIn("TerminusDuoRemoteCallSupported()", fn)
        self.assertIn("terminus_backend_is_helper_client()", fn)
        self.assertIn("krw_duo_general_pump_supported()", fn)
        pump = body(self.duo, "BOOL krw_duo_general_pump_supported(void)")
        self.assertIn("krw_duo_remotecall_milestone_is_supported()", pump)
        self.assertIn("KRWDuoRemoteCallTarget24A446H18Phone14", pump)
        self.assertIn("CFRunLoopRunInMode", pump)

    def test_pump_runs_between_commands_and_is_off_by_default(self):
        self.assertIn("krw_duo_general_set_live_pump", self.duo_h)
        self.assertIn("krw_duo_general_pump_supported", self.duo_h)
        session = body(self.duo, "static BOOL RCDuoGeneralSessionLoop(")
        self.assertIn("gRCDuoGeneral.livePump && release.usable", session)
        self.assertIn("RCDuoGeneralRunLoop(", session)
        self.assertIn("gRCDuoHeldSinceNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);", session)
        setter = body(self.duo, "void krw_duo_general_set_live_pump(BOOL enabled, unsigned sliceMs)")
        self.assertIn("gRCDuoGeneral.livePump = YES;", setter)
        self.assertIn("gRCDuoGeneral.livePump = NO;", setter)
        start = body(self.duo, "BOOL krw_duo_general_session_start_for_process(const char *processName,")
        self.assertIn("gRCDuoGeneral.livePump = NO;", start)

    def test_remote_call_wrapper_and_background_lifecycle(self):
        self.assertIn("remote_call_set_live_main_loop_pump", self.rc_h)
        wrapper = body(self.rc, "void remote_call_set_live_main_loop_pump(bool enabled, unsigned sliceMs)")
        self.assertIn("krw_duo_general_set_live_pump(enabled, sliceMs)", wrapper)
        self.assertIn("terminus_backend_is_helper_client()", wrapper)

        helper = body(self.settings, "static void settings_terminus_live_pump_set(BOOL enabled)")
        self.assertIn("remote_call_set_live_main_loop_pump(enabled, 25)", helper)
        self.assertIn("settings_terminus_live_pump_set(YES)", self.settings)
        self.assertIn("settings_terminus_live_pump_set(NO)", self.settings)

        arm = body(self.settings, "static void settings_arm_terminus_live_duo_session(void)")
        self.assertIn("kSettingsKeepAlive", arm)
        self.assertIn("ds_keepalive_apply_enabled(YES)", arm)
        self.assertIn("settings_terminus_live_pump_set(YES)", arm)
        bg = self.settings[self.settings.index("void settings_application_did_enter_background(void)"):]
        self.assertIn("settings_arm_terminus_live_duo_session();", bg)
        # Backgrounding and a run that finishes while already minimized.
        self.assertGreaterEqual(
            self.settings.count("settings_arm_terminus_live_duo_session();"), 2)

    def test_pump_covers_resign_active_and_stops_when_active_again(self):
        self.assertIn("void settings_application_will_resign_active(void);", self.settings_h)
        resign = body(self.settings, "void settings_application_will_resign_active(void)")
        self.assertIn("TerminusDuoLiveSessionSupported()", resign)
        self.assertIn("settings_has_persistent_springboard_remote_call_user()", resign)
        self.assertIn("settings_terminus_live_pump_set(YES)", resign)
        active = body(self.settings, "void settings_application_did_become_active(void)")
        self.assertLess(active.index("g_app_in_background = 0;"),
                        active.index("settings_terminus_live_pump_set(NO);"))
        self.assertIn("settings_application_will_resign_active();", self.appdelegate)
        self.assertIn("settings_application_will_resign_active();", self.scenedelegate)


if __name__ == "__main__":
    unittest.main()
