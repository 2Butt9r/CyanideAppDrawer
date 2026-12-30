#!/usr/bin/env python3
"""NiceBar Lite can clear its pill background and move labels independently."""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"
SETTINGS = (CY / "SettingsViewController.m").read_text()
HEADER = (CY / "tweaks/nicebarlite.h").read_text()
IMPL = (CY / "tweaks/nicebarlite.m").read_text()


class NiceBarLiteTests(unittest.TestCase):
    def test_background_opacity_is_saved_and_live_applied(self):
        self.assertIn("NiceBarLiteBackgroundOpacity", SETTINGS)
        self.assertIn('@"title": @"Background opacity"', SETTINGS)
        self.assertIn("kSettingsNiceBarLiteBackgroundOpacity: @92", SETTINGS)
        self.assertIn("cfg.backgroundOpacity = (double)opacity / 100.0;", SETTINGS)
        self.assertIn("double backgroundOpacity;", HEADER)
        self.assertIn("[key isEqualToString:kSettingsNiceBarLiteBackgroundOpacity]", SETTINGS)
        self.assertIn("gNBLBackgroundOpacity", IMPL)
        self.assertIn("fmin(kNBLPillBorderAlpha, gNBLBackgroundOpacity)", IMPL)
        self.assertIn("nbl_apply_label_style(gNBLLabels[i], (NiceBarLiteSlot)i)", IMPL)

    def test_each_label_has_its_own_position_offsets(self):
        self.assertIn("double xOffset;", HEADER)
        self.assertIn("double yOffset;", HEADER)
        self.assertIn("x += config.xOffset;", IMPL)
        self.assertIn("y += config.yOffset;", IMPL)
        self.assertIn("kSettingsNiceBarLiteSlotXOffsetPrefix", SETTINGS)
        self.assertIn("kSettingsNiceBarLiteSlotYOffsetPrefix", SETTINGS)
        self.assertIn('@"title": @"Choose Position…"', SETTINGS)
        self.assertIn('@"action": @"nicebar-choose-position"', SETTINGS)
        self.assertIn("presentNiceBarPositionEditorForSlot:", SETTINGS)
        self.assertIn("settings_schedule_live_apply_for_key(xKey);", SETTINGS)
        self.assertIn("UIKeyboardTypeNumbersAndPunctuation", SETTINGS)
        self.assertIn("if (newX < -200) newX = -200;", SETTINGS)


if __name__ == "__main__":
    unittest.main()
