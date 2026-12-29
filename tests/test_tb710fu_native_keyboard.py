"""Source checks only. System Settings and locked sessions need macOS testing."""
from pathlib import Path
import re
import unittest


APP = Path(__file__).resolve().parents[1] / "tools/tb710fu-touch-suite/OPDTouchControl"
SETTINGS = (APP / "OPDSettingsViews.swift").read_text(encoding="utf-8")
PAGE = SETTINGS.split("struct OPDKeyboardSettingsView: View {", 1)[1].split("// MARK:", 1)[0]
NATIVE = PAGE.split('Section("macOS 无障碍键盘") {', 1)[1].split('Section("', 1)[0]


class NativeKeyboard(unittest.TestCase):
    def test_settings_page_in_main_app(self):
        window = (APP / "OPDMainWindow.swift").read_text(encoding="utf-8")
        self.assertRegex(window, r"case \.keyboard:\s+OPDKeyboardSettingsView\(")
        build = (APP / "build_and_install.sh").read_text(encoding="utf-8")
        for source in ("OPDMainWindow.swift", "OPDSettingsViews.swift"):
            self.assertIn(f'"$SCRIPT_DIR/{source}"', build)

    def test_two_user_initiated_settings_links(self):
        links = re.findall(
            r'if let url = URL\(string: "([^"]+)"\) \{\s*Link\("([^"]+)", destination: url\)',
            NATIVE,
        )
        self.assertEqual(len(links), 2)
        self.assertEqual(links[0][0], "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Keyboard")
        self.assertIn("当前用户", links[0][1])
        self.assertEqual(links[1][0], "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")
        self.assertIn("所有用户", links[1][1])
        self.assertIn("登录后的锁屏与登录窗口不同", NATIVE)
        self.assertIn("无障碍选项", NATIVE)

    def test_section_has_no_automatic_actions_or_settings_writes(self):
        for token in ("Button(", "Toggle(", ".onAppear", ".onChange", ".task", "NSWorkspace",
                      "UserDefaults", "CFPreferences", "Process(", "CGEvent", "AXIsProcessTrusted",
                      "kbd.", "store."):
            with self.subTest(token=token):
                self.assertNotIn(token, NATIVE)


if __name__ == "__main__":
    unittest.main()
