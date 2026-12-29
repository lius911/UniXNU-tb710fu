"""Offline source checks for the Aqua pen refresh path. No SDK or device needed."""
from pathlib import Path
import unittest


APP = Path(__file__).resolve().parents[1] / "tools/tb710fu-touch-suite/OPDTouchControl"
SOURCE = (APP / "LenovoPenRefresh.swift").read_text(encoding="utf-8")


class PenRefresh(unittest.TestCase):
    def test_desktop_lifecycle(self):
        ui = (APP / "OPDLiquidGlassUI.swift").read_text(encoding="utf-8")
        login = ui.index("if Self.isLoginWindowSession")
        self.assertLess(ui.index("return\n        }", login), ui.index("penRefresh?.start()"))
        for call in ("setLocked(true)", "setLocked(false)", "stop()"):
            self.assertIn("penRefresh?." + call, ui)
        self.assertIn("guard !sleeping, !screensAsleep, !inactive, !locked else { pause()", SOURCE)
        pause = SOURCE.split("func pause()", 1)[1].split("func reconcilePolling()", 1)[0]
        for call in ("timer.invalidate()", "previous = nil"):
            self.assertIn(call, pause)

    def test_read_only_activity_and_fresh_edges(self):
        self.assertEqual(SOURCE.count("sysctlbyname("), 1)
        self.assertIn('sysctlbyname("kern.tb710fu_pen_activity", &value, &size, nil, 0)', SOURCE)
        self.assertIn("size == MemoryLayout<UInt32>.size else {\n            previous = nil", SOURCE)
        self.assertIn("value >> 2", SOURCE)
        self.assertIn("(value & 2) != 0", SOURCE)
        self.assertIn("(value & 3) == 1", SOURCE)
        self.assertIn("guard let last, !userOverride, loweredDisplay == nil", SOURCE)
        self.assertIn("activity.sequence != last.sequence || (last.docked && activity.removed)", SOURCE)

    def test_session_mode_and_ownership(self):
        self.assertIn("if change(display, from: 144, to: 120) { loweredDisplay = display }", SOURCE)
        dock = SOURCE.split("if activity.docked {", 1)[1].split("guard let last,", 1)[0]
        self.assertIn("guard last?.docked != true", dock)
        self.assertIn("if let display = loweredDisplay, change(display, from: 120, to: 144)", dock)
        self.assertIn("loweredDisplay = nil\n        userOverride = true", SOURCE)
        self.assertIn("abs(current.refreshRate - from) < 0.5", SOURCE)
        self.assertIn("CGDisplayIsBuiltin(display) != 0", SOURCE)
        self.assertIn("CGDisplayVendorNumber(display) == 0x30ae && CGDisplayModelNumber(display) == 0x710f", SOURCE)
        self.assertNotIn("CGMainDisplayID()", SOURCE)
        self.assertIn("CGDisplayIsInMirrorSet(display) == 0", SOURCE)
        for dimension in ("width", "height", "pixelWidth", "pixelHeight"):
            self.assertIn(f"$0.{dimension} == current.{dimension}", SOURCE)
        self.assertIn("CGCompleteDisplayConfiguration(config, .forSession) == .success", SOURCE)
        self.assertNotIn(".permanently", SOURCE)


if __name__ == "__main__":
    unittest.main()
