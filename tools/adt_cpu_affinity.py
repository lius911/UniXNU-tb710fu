#!/usr/bin/env python3
"""Apply the TB710FU target's live CPU layout to a generated or retained ADT."""
import argparse
import json
from pathlib import Path
import struct
import subprocess

import package_source_storage as pack


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--framework', type=Path, required=True, help='Pinned UniXNU checkout')
    parser.add_argument('--adt', type=Path, required=True)
    parser.add_argument('--cpu-device-fdt', type=Path, required=True, help='Target device /sys/firmware/fdt')
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    try:
        devicetree, _ = pack.pinned_devicetree(args.framework.resolve())
        output, report = pack.project_device_cpus(args.adt.read_bytes(), args.cpu_device_fdt.read_bytes(), devicetree)
        args.out.write_bytes(output)
    except (ValueError, OSError, struct.error, subprocess.CalledProcessError) as error:
        parser.exit(1, f'Cannot prepare CPU ADT: {error}\n')
    print(json.dumps(dict(report, sha256=pack.sha(output)), indent=2))


if __name__ == '__main__':
    main()
