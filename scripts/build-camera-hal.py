#!/usr/bin/env python3
"""Build and 4 KiB-page ad-hoc sign /System/Library/MediaCapture/ISP.mediacapture for fuxi iOS 27.

Staged into gpuaddon.bin under camera/MediaCapture/ISP.mediacapture so
patches/xnu/fuxi-camera-hal-mount.patch exposes it at /System/Library/MediaCapture/ISP.mediacapture
for cameracaptured / CMCapture.framework when the kernel publishes IOKit class "AppleCamera".
"""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

BUNDLE_ID = 'org.unixnu.fuxi.isp.mediacapture'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output_dir', type=Path, help='Directory where MediaCapture/ISP.mediacapture and report.json are written')
    parser.add_argument('target', choices=('ios27', 'ios', 'macos27'), default='ios27', nargs='?')
    args = parser.parse_args()

    device = Path(__file__).resolve().parents[1]
    out_dir = args.output_dir.expanduser().resolve()
    macos = args.target == 'macos27'
    ios27 = args.target in ('ios27', 'macos27')

    mc_dir = out_dir / 'MediaCapture'
    if mc_dir.exists():
        shutil.rmtree(mc_dir)
    mc_dir.mkdir(parents=True, exist_ok=True)

    sdk_name = 'macosx' if macos else 'iphoneos'
    sdk = subprocess.check_output(['xcrun', '--sdk', sdk_name, '--show-sdk-path'], text=True).strip()
    triple = {
        'ios': 'arm64-apple-ios17.0',
        'ios27': 'arm64e-apple-ios27.0',
        'macos27': 'arm64e-apple-macos27.0',
    }[args.target]

    src = device / 'camera/FuxiIspCapture.m'
    vcp_cfg = device / 'camera/vcp_hevc.cfg'
    dylib = mc_dir / 'ISP.mediacapture'

    subprocess.run([
        'xcrun', 'clang',
        '-target', triple,
        '-isysroot', sdk,
        '-I', str(device / 'camera'),
        '-O2',
        '-g0',
        '-fobjc-arc',
        '-fvisibility=hidden',
        '-Wall', '-Wextra', '-Werror',
        '-dynamiclib',
        '-install_name', '/System/Library/MediaCapture/ISP.mediacapture',
        '-framework', 'Foundation',
        '-framework', 'CoreFoundation',
        '-framework', 'CoreMedia',
        '-framework', 'CoreVideo',
        '-framework', 'IOSurface',
        str(src),
        '-o', str(dylib),
    ], check=True)

    exports = subprocess.check_output(['nm', '-gU', str(dylib)], text=True)
    if ' _ISPCaptureDeviceCreate' not in exports:
        raise SystemExit(f'Missing exported _ISPCaptureDeviceCreate symbol in {dylib}')

    header = dylib.read_bytes()[:16]
    magic = int.from_bytes(header[0:4], 'little')
    cputype = int.from_bytes(header[4:8], 'little')
    subtype = int.from_bytes(header[8:12], 'little') & 0xffffff
    want_subtype = 2 if ios27 else 0
    if (magic, cputype, subtype) != (0xfeedfacf, 0x100000c, want_subtype):
        raise SystemExit(f'Unexpected Mach-O header for {args.target}: {(hex(magic), hex(cputype), subtype)}')

    subprocess.run([
        'codesign', '--force', '--sign', '-', '--pagesize', '4096',
        '--identifier', BUNDLE_ID, str(dylib),
    ], check=True)

    if vcp_cfg.is_file():
        dst_cfg = mc_dir / 'vcp_hevc.cfg'
        shutil.copy2(vcp_cfg, dst_cfg)
        dst_cfg.chmod(0o644)

    info = subprocess.run(['codesign', '-dvvv', str(dylib)], capture_output=True, text=True, check=True)
    match = re.search(r'^CDHash=([0-9a-f]{40})$', info.stderr, re.M)
    if not match:
        raise SystemExit(f'codesign -dvvv reported no CDHash for {dylib}:\n{info.stderr}')
    cdhash = match.group(1)

    report = {
        'bundle_id': BUNDLE_ID,
        'target': args.target,
        'cdhash': cdhash,
        'sha256': hashlib.sha256(dylib.read_bytes()).hexdigest(),
        'size': dylib.stat().st_size,
        'directories': {
            'camera/MediaCapture': 'MediaCapture',
        },
    }
    (out_dir / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'Built {dylib} ({report["size"]} bytes, cdhash={cdhash})')


if __name__ == '__main__':
    main()
