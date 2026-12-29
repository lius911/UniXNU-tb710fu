"""Replay the saved-policy handoff with synthetic XML and binary plists."""
from pathlib import Path
import plistlib
import subprocess
import sys


def main(binary):
    root = Path(__file__).resolve().parents[3]
    boot = (root / "package/BootWatchdogPolicy.c").read_text()
    entry = boot.split("native_boot_watchdog_policy_apply(", 1)[1]
    assert entry.index("repair_wifi_service(") < entry.index("dedup_wifi_services(")
    # The before-launchd stage must leave the macOS network policy intact.
    assert "seed_preferred_order" not in boot
    assert "com.apple.airport.preferences.plist" not in boot
    assert "com.apple.wifi.known-networks.plist" not in boot
    cases = [
        ([], False, False, "first"),
        ([], False, True, ""),
        ([], True, False, ""),
        ([], True, True, "second"),
        (["second", "first"], True, False, "second"),
        (["first", "second"], True, True, "second"),
    ]
    for preferred, multiple, disabled, expected in cases:
        prefs = plistlib.dumps({"PreferredOrder": preferred}, fmt=plistlib.FMT_XML)
        data = {"wifi.network.ssid.first": {"AutoJoinDisabled": disabled}}
        if multiple:
            data["wifi.network.ssid.second"] = {}
        known = plistlib.dumps(data, fmt=plistlib.FMT_BINARY, sort_keys=False)
        # The old raw-byte scan picked "first" even when disabled or ambiguous.
        assert b"\x5f\x10\x17wifi.network.ssid.first" in known
        assert len(known) < 16384 and len(prefs) < 16384
        assert (b"<array/>" in prefs) == (not preferred)
        saved = plistlib.loads(known)
        order = plistlib.loads(prefs)["PreferredOrder"]
        sequence = "".join({"first": "1", "second": "2"}[name] for name in order)
        subprocess.run([binary, sequence, str(len(saved) - 1),
                        str(int(saved["wifi.network.ssid.first"]["AutoJoinDisabled"])), expected],
                       check=True, timeout=3)
    print("supplicant: 6 boot policy handoff cases passed")


if __name__ == "__main__":
    main(sys.argv[1])
