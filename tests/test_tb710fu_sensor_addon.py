"""Offline NGPUADD2 sensor record checks."""

from hashlib import sha256
from pathlib import Path
import runpy
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import Mock
import zlib


ROOT = Path(__file__).resolve().parents[1]
RECIPE = runpy.run_path(str(ROOT / "scripts/tb710fu_sensor_addon.py"))
with_sensor_pack = RECIPE["with_sensor_pack"]
assemble_preserved_addon = RECIPE["assemble_preserved_addon"]
Addon = RECIPE["Addon"]
record_for = RECIPE["record_for"]
PACK = (ROOT / "assets/verified/sensors.pack").read_bytes()
KEY = "EFI/UniXNU/firmware/Adsp/sensors.pack"
PIN = "27afc7f883ec2eaef81379093297fc6e9cc110fa814e18f23c62bede095e3c52"


class SensorAddon(unittest.TestCase):
    def test_combined_recipe(self):
        before = {"wifi": (0o755, b"old", b"wifi"), "other": (0o644, b"old", b"keep")}
        replacements = {"wifi": (0o755, b"new", b"wifi2"), "metal": (0o755, b"gpu", b"metal")}
        expected = with_sensor_pack(before | replacements, PACK)
        merge = SimpleNamespace(assemble=Mock(return_value=b"combined"), addon=Mock(return_value=expected))
        self.assertEqual(assemble_preserved_addon(merge, before, replacements), b"combined")
        merge.assemble.assert_called_once_with(expected)
        merge.addon.assert_called_once_with(b"combined")
        self.assertEqual(before["wifi"][1], b"old")
        self.assertNotIn(KEY, before)
        for missing in ("wifi", "other", "metal", KEY):
            merge.addon.return_value = {k: v for k, v in expected.items() if k != missing}
            with self.assertRaisesRegex(ValueError, "readback"):
                assemble_preserved_addon(merge, before, replacements)

    def test_record(self):
        original = {}
        updated = with_sensor_pack(original, PACK)
        self.assertEqual(original, {})
        self.assertEqual(list(updated), [KEY])
        mode, payload, record = updated[KEY]
        self.assertEqual((mode, payload), (0o644, PACK))
        name = KEY.encode() + b"\0"
        n, flags, size, packed = struct.unpack_from("<IIQQ", record)
        self.assertEqual((n, flags, size), (len(name), 0o644, 288793))
        start = 24 + ((n + 7) & ~7)
        self.assertEqual(record[24:start], name.ljust(start - 24, b"\0"))
        self.assertEqual(record[start + packed:], bytes((-packed) % 8))
        data = zlib.decompress(record[start:start + packed])
        self.assertEqual(sha256(data).hexdigest(), PIN)
        self.assertEqual(data, PACK)

    def test_existing_record_is_not_recompressed(self):
        # Use a different compression level so replacing the record would be observable.
        name = KEY.encode() + b"\0"
        compressed = zlib.compress(PACK, 1)
        raw = struct.pack("<IIQQ", len(name), 0o644, len(PACK), len(compressed))
        raw += name.ljust((len(name) + 7) & ~7, b"\0")
        raw += compressed.ljust((len(compressed) + 7) & ~7, b"\0")
        original = {KEY: (0o644, PACK, raw)}
        self.assertEqual(with_sensor_pack(original, PACK)[KEY][2], raw)

    def test_conflict_and_wrong_input(self):
        old = (0o644, b"other", b"old record")
        original = {KEY: old}
        with self.assertRaises(ValueError):
            with_sensor_pack(original, PACK)
        self.assertEqual(original[KEY], old)
        with self.assertRaises(ValueError):
            with_sensor_pack({}, PACK[:-1])
