"""Check the app's Bluetooth permission and explicit pairing entry points."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "tools/tb710fu-touch-suite/OPDTouchControl"
DRIVER = ROOT / "package/Tb710fuInput"


class PenPairing(unittest.TestCase):
    def test_manual_pairing_excludes_the_optional_battery_client(self):
        source = (APP / "LenovoPenPairing.swift").read_text(encoding="utf-8")
        battery = (APP / "TBPenBattery.swift").read_text(encoding="utf-8")
        build = (APP / "build_and_install.sh").read_text(encoding="utf-8")
        for path in ("LenovoPenPairing.swift", "LenovoPenRefresh.swift", "TBPenBattery.swift"):
            self.assertEqual(build.count(f'"$SCRIPT_DIR/{path}"'), 1)
        self.assertIn("TBPenBattery.shared.setPairingActive(active)", source)
        search = source.split("func search()", 1)[1].split("private func endPairingMode()", 1)[0]
        self.assertLess(search.index("active = true"), search.index("CBCentralManager(delegate:"))
        cancel = source.split("func cancel(", 1)[1].split("private func explainBluetoothAccess", 1)[0]
        self.assertLess(cancel.index("manager = nil"), cancel.index("active = false"))
        gate = battery.split("private func reconcileSession()", 1)[1].split("reader.start(self)", 1)[0]
        self.assertIn("guard requested, !pairingActive else {", gate)
        self.assertLess(gate.index("session?.stop()"), gate.index("let reader = TBPenSession()"))
        self.assertIn("guard session == nil else { return }", gate)

    def test_denial_precedes_scanning_and_links_to_privacy(self):
        source = (APP / "LenovoPenPairing.swift").read_text(encoding="utf-8")
        build = (APP / "build_and_install.sh").read_text(encoding="utf-8")
        self.assertIn("<key>NSBluetoothAlwaysUsageDescription</key>", build)
        search = source.split("func search()", 1)[1].split("CBCentralManager(delegate:", 1)[0]
        self.assertIn("CBManager.authorization", search)
        self.assertRegex(search, r"if access == \.denied \|\| access == \.restricted \{\s*"
                                 r"explainBluetoothAccess\(access\)\s*return")
        self.assertIn("case .unauthorized: explainBluetoothAccess(CBManager.authorization)", source)
        self.assertIn("if enabled && connection.needsBluetoothAccess", source)
        self.assertIn("com.apple.settings.PrivacySecurity.extension?Privacy_Bluetooth", source)
        self.assertEqual(source.count("manager.connect("), 1)
        self.assertIn("connection.connect(candidate)", source)

    def test_manual_search_only(self):
        source = (APP / "LenovoPenPairing.swift").read_text(encoding="utf-8")
        self.assertEqual(source.count("setPenPairing(true)"), 1)
        powered = source.split("case .poweredOn:", 1)[1].split("case .unknown:", 1)[0]
        self.assertLess(powered.index("authorization == .allowedAlways"),
                        powered.index("setPenPairing(true)"))
        self.assertLess(powered.index("setPenPairing(true)"), powered.index("scanForPeripherals"))
        self.assertIn("setPenPairing(false)", source)
        self.assertIn("endPairingMode()", source.split("func cancel(", 1)[1].split("timeout?.cancel", 1)[0])
        self.assertIn("endPairingMode()", source.split("func connect(", 1)[1].split("manager.connect(", 1)[0])
        self.assertIn("NSWorkspace.screensDidSleepNotification", source)
        self.assertIn(".onDisappear { connection.cancel() }", source)
        self.assertIn("if !on { connection.cancel() }", source)
        self.assertIn('writeSysctlInt("kern.tb710fu_pen_pairing", searching)',
                      (APP / "OPDTelemetryBridge.mm").read_text(encoding="utf-8"))

    def test_manual_search_worker(self):
        driver = (DRIVER / "Tb710fuInputProbe.cpp").read_text(encoding="utf-8")
        parts = [
            r"""
#include <cassert>
#include <cstdint>
#include <cstring>
#include "Tb710fuNvt.h"
static bool off, gUseGpioSpi;
static uint64_t ns = 123;
static unsigned failStart, failStop, logs;
static tb710fu_nvt_chip gChip;
static int gGeni;
static char events[64];
uint64_t now_ns() { return ns; }
bool tb710fu_backlight_is_off() { return off; }
void tb710fu_pen_dock_off() {}
void tb710fu_geni_recover(int*) {}
int tb710fu_pen_get(void);
void tb710fu_pen_pairing_set(int);
void tb710fu_nvt_pen_begin(tb710fu_nvt_pen_cmd *cmd, int mode) {
    *cmd = {};
    cmd->mode = mode;
    cmd->pending = 1;
}
void tb710fu_nvt_pen_step(tb710fu_nvt_chip*, tb710fu_nvt_pen_cmd *cmd, uint64_t now) {
    assert(now >= cmd->due_ns);
    if (!cmd->attempts++) {
        events[logs++] = '0' + cmd->mode;
    } else {
        cmd->pending = 0;
        cmd->rc = ((cmd->mode == 2 && failStart) || (cmd->mode == 3 && failStop))
                ? TB710FU_NVT_ERR_TIMEOUT : TB710FU_NVT_OK;
    }
}
""",
            driver[driver.index("volatile int32_t gPenEnabled"):driver.index("volatile uint32_t gPenHidReady")],
            driver[driver.index("void apply_pen_mode()"):driver.index("static int pen_write(")],
            driver[driver.index('extern "C" int tb710fu_pen_get('):driver.index('extern "C" size_t tb710fu_touch_status(')].replace('extern "C" ', ''),
            r"""
void complete() {
    assert(gPenCommand.pending);
    const unsigned before = logs;
    ns = gPenCommand.due_ns - 1;
    service_pen_pairing();
    assert(gPenCommand.pending && logs == before);
    ++ns;
    service_pen_pairing();
    assert(!gPenCommand.pending);
}
void reset() {
    logs = 0;
    memset(events, 0, sizeof events);
    failStart = failStop = 0;
    off = false;
    gPenDirty = 0;
    gPenEnabled = 1;
    gPenPairActiveUntilNs = gPenPairUntilNs = 0;
    gPenCommand = {};
}
int main() {
    for (int mode = 0; mode <= 7; ++mode) {
        reset();
        off = true;
        tb710fu_pen_pairing_set(1);
        service_pen_pairing();
        assert(!logs);
        off = false;
        tb710fu_pen_set(0);
        tb710fu_pen_pairing_set(1);
        service_pen_pairing();
        complete();
        assert(!strcmp(events, "0") && !tb710fu_pen_pairing_get());
        tb710fu_pen_set(1);
        service_pen_pairing();
        complete();
        assert(!strcmp(events, "01"));
        reset();
        failStart = mode == 4;
        failStop = mode == 5;
        const uint64_t begin = ns;
        tb710fu_pen_pairing_set(1);
        if (mode == 6) {
            tb710fu_pen_pairing_set(0);
            service_pen_pairing();
            assert(!logs);
            continue;
        }
        service_pen_pairing();
        complete();
        assert(!strcmp(events, "2"));
        assert(uint8_t(gPenCommandStatus) == 2 && !(gPenCommandStatus & 0x100));
        assert(int32_t(gPenCommandStatus >> 32) == (failStart ? TB710FU_NVT_ERR_TIMEOUT : 0));
        if (mode != 4) {
            ns = begin + 29999999999ull;
            service_pen_pairing();
            assert(!strcmp(events, "2") && tb710fu_pen_pairing_get());
        }
        switch (mode) {
        case 0: ++ns; break;
        case 1: tb710fu_pen_pairing_set(0); break;
        case 2: off = true; break;
        case 3: tb710fu_pen_set(0); break;
        case 4: break;
        case 5: tb710fu_pen_pairing_set(0); break;
        case 7: tb710fu_pen_pairing_set(0); tb710fu_pen_pairing_set(1); break;
        }
        service_pen_pairing();
        complete();
        service_pen_pairing();
        complete();
        assert(!strcmp(events, mode == 3 ? "230" : "231"));
        if (mode == 7) {
            service_pen_pairing();
            complete();
            assert(!strcmp(events, "2312"));
            tb710fu_pen_pairing_set(0);
            service_pen_pairing();
            complete();
            service_pen_pairing();
            complete();
            assert(!strcmp(events, "231231"));
        }
        assert(!tb710fu_pen_pairing_get());
        const unsigned before = logs;
        off = false;
        service_pen_pairing();
        assert(logs == before);
    }
    // A search arriving during the support ACK cannot take the mailbox.
    reset();
    apply_pen_mode();
    service_pen_pairing();
    tb710fu_pen_pairing_set(1);
    complete();
    service_pen_pairing();
    assert(!strcmp(events, "12"));
    // A disabled pen cancels an unacknowledged start at the next safe time.
    tb710fu_pen_set(0);
    service_pen_pairing();
    assert(!strcmp(events, "12"));
    ns = gPenCommand.due_ns;
    service_pen_pairing();
    complete();
    service_pen_pairing();
    complete();
    assert(!strcmp(events, "1230"));
}
""",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "pen-pair.cpp"
            src.write_text("\n".join(parts), encoding="utf-8")
            binary = src.with_suffix(".exe")
            subprocess.run([*shlex.split(os.environ.get("CXX", "c++")),
                            *shlex.split(os.environ.get("CXXFLAGS", "")), "-std=c++17", "-I", str(DRIVER),
                            str(src), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
