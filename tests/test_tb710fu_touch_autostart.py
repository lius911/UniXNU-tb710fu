"""Exercise desktop login registration in a temporary home, without macOS services."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
INSTALL = ROOT / "tools/tb710fu-controls/install-touch-autostart.sh"
LABEL = "org.unixnu.opd-touch-ui"


class TouchLogin(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="touch login ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.agent = self.home / "Library/LaunchAgents" / (LABEL + ".plist")
        self.app = self.home / "Applications/OPDTouchControl.app/Contents"
        self.exe = self.app / "MacOS/OPDTouchControl"
        self.exe.parent.mkdir(parents=True)
        self.exe.touch(mode=0o755)
        (self.app / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": "org.unixnu.OPDTouchControl"}))
        self.script = self.home / "install.sh"
        self.script.write_text(INSTALL.read_text().replace(
            '$(dirname "$0")', str(INSTALL.parent)).replace(
            '"/Library/LaunchAgents/', '"$HOME/system/LaunchAgents/'))
        tool = self.home / "plutil"
        tool.write_text("""#!/usr/bin/env python3
from pathlib import Path
import plistlib, sys
op, *args, name = sys.argv[1:]
path = Path(name)
root = obj = plistlib.loads(path.read_bytes())
if op == '-lint':
    sys.exit(0)
key, mode, *value = args
key = key.split('.')
for part in key[:-1]:
    obj = obj[part]
last = int(key[-1]) if isinstance(obj, list) else key[-1]
if op == '-extract' and mode == 'raw':
    print(obj[last])
elif op == '-replace' and mode == '-string':
    obj[last], = value
    path.write_bytes(plistlib.dumps(root))
else:
    sys.exit(2)
""")
        tool.chmod(0o755)

    def register(self, loaded=False):
        mock = """
id() { echo 501; }
stat() { echo 501; }
codesign() { [[ "$1" == --verify ]]; }
launchctl() {
    echo "$*" >> "$HOME/calls"
    [[ "$*" == "print gui/501/org.unixnu.opd-touch-ui" && "$LOADED" == 1 ]]
}
source "$1"
"""
        env = dict(HOME=str(self.home), LOADED=str(int(loaded)),
                   PATH=str(self.home) + os.pathsep + os.defpath)
        return subprocess.run(["bash", "--noprofile", "--norc", "-c", mock,
                               "test", str(self.script)], env=env, capture_output=True, text=True)

    def test_next_login_only_and_repeat(self):
        result = self.register()
        self.assertEqual(result.returncode, 0, result.stderr)
        agent = plistlib.loads(self.agent.read_bytes())
        self.assertEqual(agent["Label"], LABEL)
        self.assertEqual(agent["ProgramArguments"], [str(self.exe)])
        self.assertEqual(agent["LimitLoadToSessionType"], "Aqua")
        self.assertTrue(agent["RunAtLoad"] and agent["KeepAlive"])
        before = self.agent.stat().st_mtime_ns
        self.assertEqual(self.register(loaded=True).returncode, 0)
        self.assertEqual(self.agent.stat().st_mtime_ns, before)
        self.assertEqual((self.home / "calls").read_text().splitlines(), ["print gui/501/" + LABEL])

    def test_existing_registrations_are_not_replaced(self):
        self.assertNotEqual(self.register(loaded=True).returncode, 0)
        self.assertFalse(self.agent.exists())
        system = self.home / "system/LaunchAgents" / self.agent.name
        system.parent.mkdir(parents=True)
        system.touch()
        self.assertNotEqual(self.register().returncode, 0)
        self.assertFalse(self.agent.exists())
        system.unlink()
        self.agent.parent.mkdir(parents=True)
        other = plistlib.dumps({"Label": LABEL, "ProgramArguments": ["/Applications/other"]})
        self.agent.write_bytes(other)
        self.assertNotEqual(self.register().returncode, 0)
        self.assertEqual(self.agent.read_bytes(), other)


if __name__ == "__main__":
    unittest.main()
