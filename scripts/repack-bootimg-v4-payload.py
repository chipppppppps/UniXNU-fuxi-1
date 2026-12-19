#!/usr/bin/env python3
"""Replace the FUXIESP payload volume contents of a working fuxi iOS27 boot.img (Android v4, uncompressed kernel).

The kernel part of the boot image is shim + UEFI FD + FAT32 payload volume (label FUXIESP), the layout
UniXNU's [bootimg] payload = "image" writes. The volume keeps its offset and size, so the ARM64 image header
and the boot image header stay valid; every byte outside the volume is kept. The volume's EFI/UniXNU tree is
replaced by the payload stage directory of `unixnu build payload`.

  repack-bootimg-v4-payload.py --boot boot.img --stage .../payload/stage --output new-boot.img
Uses hdiutil (no sudo). The input boot image is never modified.
"""
import argparse
import hashlib
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

PAGE = 4096


def sha(data):
    return hashlib.sha256(data).hexdigest()


def volume(kernel):
    at = kernel.find(b'FUXIESP    FAT32   ')
    if at < 0:
        raise SystemExit('FUXIESP payload volume not found')
    start = at - 0x47
    if kernel[start + 510:start + 512] != b'\x55\xaa':
        raise SystemExit('payload boot sector signature missing')
    bps = struct.unpack_from('<H', kernel, start + 11)[0]
    total = struct.unpack_from('<I', kernel, start + 32)[0] or struct.unpack_from('<H', kernel, start + 19)[0]
    return start, total * bps


def files(root):
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob('*')) if p.is_file()}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--boot', required=True, type=Path)
    parser.add_argument('--stage', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    if args.output.resolve() == args.boot.resolve():
        raise SystemExit('refusing to overwrite the input boot image')
    image = args.boot.read_bytes()
    if image[:8] != b'ANDROID!' or struct.unpack_from('<I', image, 40)[0] != 4:
        raise SystemExit('expected an Android version 4 boot image')
    kernel_size = struct.unpack_from('<I', image, 8)[0]
    kernel = image[PAGE:PAGE + kernel_size]
    if kernel[56:60] != b'ARM\x64':
        raise SystemExit('kernel part is not an uncompressed ARM64 image')
    start, size = volume(kernel)
    if start + size > len(kernel):
        raise SystemExit('payload volume runs past the kernel part')
    stage = files(args.stage)
    if 'EFI/UniXNU/Payloads/kernel.macho' not in stage:
        raise SystemExit('stage has no EFI/UniXNU/Payloads/kernel.macho')

    with tempfile.TemporaryDirectory(prefix='uxboot') as tmp:
        tmp = Path(tmp)
        vol, mnt = tmp / 'payload.img', tmp / 'mnt'
        vol.write_bytes(kernel[start:start + size])
        mnt.mkdir()
        subprocess.run(['hdiutil', 'attach', '-nobrowse', '-mountpoint', mnt, vol], check=True, stdout=subprocess.DEVNULL)
        try:
            old = files(mnt)
            shutil.rmtree(mnt / 'EFI/UniXNU')
            shutil.copytree(args.stage / 'EFI/UniXNU', mnt / 'EFI/UniXNU')
            for junk in ('.fseventsd', '.Spotlight-V100', '.Trashes'):
                shutil.rmtree(mnt / junk, ignore_errors=True)
            for dot in mnt.rglob('._*'):
                dot.unlink()
        finally:
            subprocess.run(['hdiutil', 'detach', mnt], check=True, stdout=subprocess.DEVNULL)
        new_volume = vol.read_bytes()
    if len(new_volume) != size:
        raise SystemExit('payload volume size changed')
    at = PAGE + start
    out = image[:at] + new_volume + image[at + size:]
    args.output.write_bytes(out)

    # Verify: everything outside the volume is unchanged and the volume holds exactly the stage files.
    if len(out) != len(image) or out[:at] != image[:at] or out[at + size:] != image[at + size:]:
        raise SystemExit('verification failed: bytes outside the payload volume differ')
    with tempfile.TemporaryDirectory(prefix='uxcheck') as tmp:
        tmp = Path(tmp)
        (tmp / 'payload.img').write_bytes(out[at:at + size])
        (tmp / 'mnt').mkdir()
        subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-mountpoint', tmp / 'mnt', tmp / 'payload.img'],
                       check=True, stdout=subprocess.DEVNULL)
        try:
            readback = files(tmp / 'mnt')
        finally:
            subprocess.run(['hdiutil', 'detach', tmp / 'mnt'], check=True, stdout=subprocess.DEVNULL)
    readback = {k: v for k, v in readback.items() if k.startswith('EFI/UniXNU/')}
    if {k: sha(v) for k, v in readback.items()} != {k: sha(v) for k, v in stage.items()}:
        raise SystemExit('verification failed: payload volume contents differ from the stage')
    for name in sorted(stage):
        before = old.get(name)
        print(f'{name}: {len(before) if before is not None else "-"} -> {len(stage[name])} bytes')
    print(f'input  {args.boot} sha256 {sha(image)}')
    print(f'output {args.output} sha256 {sha(out)} ({len(out)} bytes)')
    print('verified: header, shim, UEFI FD and tail unchanged; payload volume holds exactly the stage files')


if __name__ == '__main__':
    main()
