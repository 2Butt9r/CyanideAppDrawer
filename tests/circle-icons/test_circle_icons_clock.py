#!/usr/bin/env python3
"""Circle Icons: Clock image views made after the run are round too, and only
until Circle Icons is turned off."""
import re
import unittest
from pathlib import Path

SOURCE = (Path(__file__).resolve().parents[2] / "Cyanide/tweaks/circleicons.m").read_text()


def body(name):
    start = re.search(r"^[\w ]+\*?%s\([^;]*?\)\n\{" % name, SOURCE, re.M).start()
    return SOURCE[start:SOURCE.index("\n}\n", start)]


class ClockTests(unittest.TestCase):
    def test_apply_sets_the_rule_after_the_icons(self):
        apply = body("circleicons_apply_in_session")
        self.assertLess(apply.index("circle_all(home, fraction"), apply.index("circle_new_clocks(fraction, width)"))

    def test_a_missing_rule_does_not_fail_the_run(self):
        apply = body("circleicons_apply_in_session")
        self.assertNotIn("return false", apply[apply.index("circle_new_clocks(fraction, width)"):])

    def test_stop_drops_the_rule_before_the_icons(self):
        stop = body("circleicons_stop_in_session")
        self.assertLess(stop.index("circle_new_clocks(0, width)"), stop.index("circle_all(&homes[i], 0"))

    def test_corners_are_never_empty(self):
        # SpringBoard crashed when the rule was given nil corners.
        rule = body("circle_clock_rule")
        self.assertLess(rule.index("bool ok = r_is_objc_ptr(corners);\n    if (ok) {"), rule.index("setCornerConfiguration:"))

    def test_open_folders_keep_the_usual_shape(self):
        self.assertIn('circle_clock_rule("SBFloatyFolderView", "SBRootFolderView", 0, 0)',
                      body("circle_new_clocks"))

    def test_clocks_already_made_get_the_same_corners(self):
        # Their layer's cornerRadius is ignored once UIKit's corners were set.
        self.assertIn("circle_clocks(images, fraction)", body("circle_all"))
        self.assertIn("circle_corners(fraction, width)", body("circle_clocks"))


class RoundnessTests(unittest.TestCase):
    ROOT = Path(__file__).resolve().parents[2] / "Cyanide"

    def number(self, name, text):
        return float(re.search(name + r"\s*=?\s*([\d.]+)", text).group(1))

    def test_every_roundness_is_told_from_the_usual_corner(self):
        header = (self.ROOT / "tweaks/circleicons.h").read_text()
        least = self.number("CIRCLE_ICONS_ROUNDNESS_MIN", header) / 200
        self.assertEqual(self.number("CIRCLE_ICONS_ROUNDNESS_MAX", header), 100)
        most_usual = self.number("CIRCLE_USUAL_MOST", SOURCE)
        self.assertLess(self.number("CIRCLE_USUAL_CORNER", SOURCE), most_usual)
        self.assertLess(most_usual, least)
        # Home Layout must not take them for the icons' own corners either.
        layout = (self.ROOT / "tweaks/darksword_layout.m").read_text()
        self.assertIn("cur.cornerRadius > cur.width * %g)" % most_usual, layout)

    def test_a_circle_is_the_default(self):
        settings = (self.ROOT / "SettingsViewController.m").read_text()
        self.assertIn("kSettingsCircleIconsRoundness: @(CIRCLE_ICONS_ROUNDNESS_MAX)", settings)

    def test_a_change_waits_for_the_next_run(self):
        settings = (self.ROOT / "SettingsViewController.m").read_text()
        change = settings.index("[key isEqualToString:kSettingsCircleIconsRoundness]) {")
        self.assertIn("settings_mark_tweak_applied(kSettingsCircleIconsEnabled, NO);", settings[change:change + 250])

    def test_the_slider_is_translated(self):
        for file in self.ROOT.glob("Localization-*.plist"):
            text = file.read_text()
            self.assertIn("<key>Roundness</key>", text, file.name)
            self.assertIn("<key>At the highest value icons are circles.", text, file.name)


if __name__ == "__main__":
    unittest.main()
