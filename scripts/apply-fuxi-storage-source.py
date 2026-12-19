#!/usr/bin/env python3
"""Apply the device root partition policy to the resolved official ShengUfs source."""
from pathlib import Path
import os
import subprocess

root = Path.cwd()
device = Path(os.environ.get('UNIXNU_DEVICE', Path(__file__).resolve().parents[1]))
source = root / 'drivers/ShengUfs'
patch = device / 'patches/components/ShengUfs-fuxi-root.patch'
def apply(*flags, check=True):
    return subprocess.run(['git', '-C', str(source.resolve()), 'apply', *flags, str(patch.resolve())],
                          check=check, capture_output=not check)

if apply('--reverse', '--check', check=False).returncode:
    apply('--check')
    apply()
apply('--reverse', '--check')
if 'int native_ufs_root_diagnostics (' not in (source / 'NativeUfs.cpp').read_text():
    raise SystemExit('Missing fuxi UFS root diagnostics after patch')
print('Verified ShengUfs fuxi root partition policy')
