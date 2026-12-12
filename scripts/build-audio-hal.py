#!/usr/bin/env python3
"""Build and 4 KiB-page ad-hoc sign the CoreAudio AudioServerPlugIn bundle (ShengAudio.driver).

Staged into gpuaddon.bin under audio/ShengAudio.driver/ so patches/xnu/fuxi-audio-hal-mount.patch
overlays it at /System/Library/Audio/Plug-Ins/HAL/ShengAudio.driver for audiomxd.
Uses Apple's official macOS SDK CoreAudio AudioServerPlugIn headers (matching UniXNU-sheng) so
every selector FourCC, UUID, and struct layout matches iOS 27 audiomxd's exact ABI.
"""
import argparse
import json
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path


BUNDLE_ID = 'org.unixnu.sheng.audio'
COREAUDIO_HEADERS = ('AudioServerPlugIn.h', 'AudioHardwareBase.h', 'AudioHardware.h')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output_dir', type=Path, help='Directory where ShengAudio.driver and report.json are written')
    parser.add_argument('target', choices=('ios27', 'ios', 'macos27'), default='ios27', nargs='?')
    args = parser.parse_args()

    device = Path(__file__).resolve().parents[1]
    out_dir = args.output_dir.expanduser().resolve()
    macos = args.target == 'macos27'
    ios27 = args.target in ('ios27', 'macos27')

    bundle = out_dir / 'ShengAudio.driver'
    if bundle.exists():
        shutil.rmtree(bundle)
    contents = bundle / 'Contents' if macos else bundle
    code_dir = contents / 'MacOS' if macos else bundle
    code_dir.mkdir(parents=True, exist_ok=True)

    mac_sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    sdk = mac_sdk if macos else subprocess.check_output(
        ['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'],
        text=True,
    ).strip()
    triple = {
        'ios': 'arm64-apple-ios17.0',
        'ios27': 'arm64e-apple-ios27.0',
        'macos27': 'arm64e-apple-macos27.0',
    }[args.target]

    src = device / 'hal/ShengAudioPlugIn.c'
    exe = code_dir / 'ShengAudio'
    with tempfile.TemporaryDirectory(prefix='sheng-audio-hal-hdrs-') as tmp:
        tmp_path = Path(tmp)
        ca_headers = tmp_path / 'CoreAudio'
        ca_headers.mkdir()
        mac_ca = Path(mac_sdk) / 'System/Library/Frameworks/CoreAudio.framework/Headers'
        for name in COREAUDIO_HEADERS:
            header = mac_ca / name
            if not header.is_file():
                raise SystemExit(f'Missing macOS SDK CoreAudio header: {header}')
            (ca_headers / name).symlink_to(header)
        if not macos and not (Path(sdk) / 'System/Library/Frameworks/IOKit.framework/Headers/IOKitLib.h').is_file():
            mac_iokit = Path(mac_sdk) / 'System/Library/Frameworks/IOKit.framework/Headers'
            if mac_iokit.is_dir():
                (tmp_path / 'IOKit').symlink_to(mac_iokit)

        subprocess.run([
            'xcrun', 'clang',
            '-target', triple,
            '-isysroot', sdk,
            '-I', str(tmp_path),
            '-I', str(device / 'package'),
            '-O2',
            '-g0',
            '-fvisibility=hidden',
            '-Wall', '-Wextra', '-Werror',
            '-bundle',
            '-framework', 'CoreFoundation',
            '-framework', 'IOKit',
            str(src),
            '-o', str(exe),
        ], check=True)

    for dsym in bundle.rglob('*.dSYM'):
        if dsym.is_dir():
            shutil.rmtree(dsym)

    exports = subprocess.check_output(['nm', '-gU', str(exe)], text=True)
    if ' _ShengAudio_Create' not in exports:
        raise SystemExit(f'Missing exported _ShengAudio_Create symbol in {exe}')

    header = exe.read_bytes()[:16]
    magic = int.from_bytes(header[0:4], 'little')
    cputype = int.from_bytes(header[4:8], 'little')
    subtype = int.from_bytes(header[8:12], 'little') & 0xffffff
    want_subtype = 2 if ios27 else 0
    if (magic, cputype, subtype) != (0xfeedfacf, 0x100000c, want_subtype):
        raise SystemExit(f'Unexpected Mach-O header for {args.target}: {(hex(magic), hex(cputype), subtype)}')

    info_src = device / 'hal/Info.plist'
    if macos:
        info = plistlib.loads(info_src.read_bytes())
        info['CFBundleSupportedPlatforms'] = ['MacOSX']
        info.pop('MinimumOSVersion', None)
        info['LSMinimumSystemVersion'] = '27.0'
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML))
    else:
        shutil.copy(info_src, contents / 'Info.plist')

    subprocess.run([
        'codesign', '--force', '--sign', '-', '--pagesize', '4096',
        '--identifier', BUNDLE_ID, str(bundle),
    ], check=True)
    machos = [
        p for p in bundle.rglob('*')
        if p.is_file() and p.read_bytes()[:4] in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe')
    ]
    if machos != [exe]:
        raise SystemExit(f'Unexpected Mach-O files in {bundle}: {[str(p) for p in machos]}')
    subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True)
    subprocess.run(['codesign', '--verify', '--strict', str(exe)], check=True)
    detail = subprocess.run(
        ['codesign', '--display', '--verbose=4', str(bundle)],
        check=True, capture_output=True, text=True,
    ).stderr
    match = re.search(r'^CDHash=([a-f0-9]{40})$', detail, re.M)
    if not match or not re.search(r'^Page size=4096$', detail, re.M):
        raise SystemExit(f'Unexpected codesign output for {bundle}:\n{detail}')
    cdhash = match[1]

    report = {
        'target': args.target,
        'bundle': 'ShengAudio.driver',
        'identifier': BUNDLE_ID,
        'executable_bytes': exe.stat().st_size,
        'cdhash': cdhash,
    }
    (out_dir / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'PASS: ShengAudio.driver built and 4K-signed ({exe.stat().st_size} bytes, CDHash {cdhash})')


if __name__ == '__main__':
    main()
