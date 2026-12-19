#!/usr/bin/env python3
"""Pack the Android sensor files the ADSP sensors PD reads into one SSCPACK1 file (format: package/SensorsPack.h).

usage: make-sensor-pack.py STAGE OUT
STAGE holds what was pulled from the phone's Android: vendor/ (/vendor/etc/sensors), odm/ (/odm/etc/sensors),
persist/ (/mnt/vendor/persist/sensors), soc0/ (/sys/devices/soc0). The result goes into the gpuaddon as sensors/pack.bin
(/private/var/ngpu/sensors/pack.bin on the phone). The files are the phone's own; neither they nor the pack go into git.
"""
import struct
import sys
from pathlib import Path

MAP = {'vendor': '/vendor/etc/sensors', 'odm': '/odm/etc/sensors', 'persist': '/mnt/vendor/persist/sensors', 'soc0': '/sys/devices/soc0'}


def main():
    stage, out = Path(sys.argv[1]), Path(sys.argv[2])
    files, dirs = {}, set()
    for local, target in MAP.items():
        root = stage / local
        if not root.is_dir():
            continue
        for p in sorted(root.rglob('*')):
            name = target + '/' + p.relative_to(root).as_posix()
            if p.is_dir():
                dirs.add(name)
            elif p.is_file():
                files[name] = p.read_bytes()
        dirs.add(target)
    for name in list(files) + list(dirs):   # every ancestor is a directory
        parts = name.split('/')
        for i in range(2, len(parts)):
            dirs.add('/'.join(parts[:i]))
    names = sorted(set(files) | dirs, key=lambda s: s.encode())
    name_area = bytearray()
    name_at = {}
    for n in names:
        name_at[n] = len(name_area)
        name_area += n.encode() + b'\0'
    data_start = 32 + 24 * len(names) + len(name_area)
    table = bytearray()
    blobs = bytearray()
    for n in names:
        if n in files:
            table += struct.pack('<QQII', data_start + len(blobs), len(files[n]), name_at[n], 0)
            blobs += files[n]
        else:
            table += struct.pack('<QQII', 0, 0, name_at[n], 1)
    body = bytes(table) + bytes(name_area)
    total = 32 + len(body) + len(blobs)
    header = b'SSCPACK1' + struct.pack('<IIQII', len(names), len(name_area), total, sum(body) & 0xffffffff, 0)
    out.write_bytes(header + body + bytes(blobs))
    print(f'{out}: {len(files)} files, {len(dirs)} directories, {total} bytes')


if __name__ == '__main__':
    main()
