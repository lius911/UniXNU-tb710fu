# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compose the TB710FU preserve-data NGPUADD2 from the kernel and Metal outputs.

This stage handles the addon only. The signed image recipe must still match
the executable hashes to its signed inputs and verify the final trust cache.
"""

from hashlib import sha256
from pathlib import Path
import struct
import zlib


SENSOR_PATH = "EFI/UniXNU/firmware/Adsp/sensors.pack"
SENSOR_SHA256 = "27afc7f883ec2eaef81379093297fc6e9cc110fa814e18f23c62bede095e3c52"


class Addon:
    """NGPUADD2 record layout used by UniXNU make-gpu-addon."""

    @staticmethod
    def addon(blob: bytes) -> dict:
        magic, count, flags, total = struct.unpack_from("<8sIIQ", blob)
        if magic != b"NGPUADD2" or flags or total != len(blob):
            raise ValueError("invalid NGPUADD2 header")
        entries = {}
        pos = 24
        for _ in range(count):
            start = pos
            n, mode, size, packed = struct.unpack_from("<IIQQ", blob, pos)
            pos += 24
            raw = blob[pos:pos + n]
            if not 0 < n <= 160 or len(raw) != n or raw[-1] or b"\0" in raw[:-1]:
                raise ValueError("invalid NGPUADD2 path")
            name = raw[:-1].decode()
            if name in entries or name.startswith("/") or ".." in name.split("/"):
                raise ValueError("ambiguous NGPUADD2 path")
            pos += (n + 7) & ~7
            content = zlib.decompress(blob[pos:pos + packed])
            pos += (packed + 7) & ~7
            if len(content) != size or pos > total:
                raise ValueError(f"incomplete NGPUADD2 record {name}")
            entries[name] = (mode, content, blob[start:pos])
        if pos != total:
            raise ValueError("incorrect NGPUADD2 extent")
        return entries

    @staticmethod
    def assemble(entries: dict) -> bytes:
        body = b"".join(entry[2] for entry in entries.values())
        return struct.pack("<8sIIQ", b"NGPUADD2", len(entries), 0, 24 + len(body)) + body


def record_for(path: str, mode: int, content: bytes) -> tuple:
    name = path.encode() + b"\0"
    packed = zlib.compress(content, 9)
    header = struct.pack("<IIQQ", len(name), mode, len(content), len(packed))
    record = header + name + bytes(-len(name) % 8) + packed + bytes(-len(packed) % 8)
    return mode, content, record


def with_sensor_pack(entries: dict, sensor_pack: bytes) -> dict:
    """Return a copy of m.addon entries with assets/verified/sensors.pack included.

    Each value is (mode, unpacked bytes, original record). m.assemble consumes
    the record verbatim, so keep an existing matching entry even if it was
    compressed differently.
    """
    if sha256(sensor_pack).hexdigest() != SENSOR_SHA256:
        raise ValueError("unexpected assets/verified/sensors.pack SHA-256")
    result = entries.copy()
    if SENSOR_PATH in entries:
        if entries[SENSOR_PATH][1] != sensor_pack:
            raise ValueError(f"conflicting addon entry {SENSOR_PATH}")
        return result

    result[SENSOR_PATH] = record_for(SENSOR_PATH, 0o644, sensor_pack)
    return result


def assemble_preserved_addon(m, before: dict, replacements: dict) -> bytes:
    """Build the combined NGPUADD2 payload using the preserve recipe's merge module.

    before is m.addon(original_blob). The caller supplies the already selected
    and verified Wi-Fi, Metal, etc. records in the same format. The sensor
    registry is a separate data file and needs no executable trust entry.
    """
    pack = (Path(__file__).resolve().parents[1] / "assets/verified/sensors.pack").read_bytes()
    entries = with_sensor_pack(before | replacements, pack)
    addon = m.assemble(entries)
    actual = m.addon(addon)
    if actual != entries or actual[SENSOR_PATH][:2] != (0o644, pack):
        raise ValueError("NGPUADD2 combined payload readback mismatch")
    return addon


def include_board_sensors(metal_blob: bytes) -> bytes:
    """Called after make-gpu-addon, before the Metal size check and receipt."""
    return assemble_preserved_addon(Addon, Addon.addon(metal_blob), {})
