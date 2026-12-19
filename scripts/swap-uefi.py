#!/usr/bin/env python3
"""swap-uefi.py IN.img FD OUT.img: replace the 3 MiB UEFI FD of a fuxi v4 boot image and the shim's
FNV-1a checksum of it (InPlace.S resets the phone when they differ); every other byte is kept."""
import struct, sys, hashlib
src, fd, dst = sys.argv[1:]
assert src != dst
d = open(src, 'rb').read(); f = open(fd, 'rb').read()
assert d[:8] == b'ANDROID!' and struct.unpack_from('<I', d, 40)[0] == 4
at = 4096 + 0x1000
assert len(f) == 0x300000 and f[40:44] == b'_FVH' and d[at+40:at+44] == b'_FVH'
assert struct.unpack_from('<Q', d, at+32)[0] == struct.unpack_from('<Q', f, 32)[0] == len(f)
assert d.find(b'FUXIESP    FAT32   ') - 0x47 == at + len(f)
def fnv(b):
    h = 0x811c9dc5
    for x in b: h = ((h ^ x) * 0x01000193) & 0xffffffff
    return h
shim = d[4096:at]; lit = struct.pack('<II', 0x811c9dc5, 0x01000193)
assert shim.count(lit) == 1
c = 4096 + shim.index(lit) + 8
assert struct.unpack_from('<I', d, c)[0] == fnv(d[at:at+len(f)]), 'input shim checksum does not match its own FD'
o = d[:c] + struct.pack('<I', fnv(f)) + d[c+4:at] + f + d[at+len(f):]
open(dst, 'wb').write(o); r = open(dst, 'rb').read()
assert len(r) == len(d) and r[:c] == d[:c] and r[c+4:at] == d[c+4:at] and struct.unpack_from('<I', r, c)[0] == fnv(r[at:at+len(f)]) and r[at+len(f):] == d[at+len(f):] and r[at:at+len(f)] == f
print('verified: only the UEFI FD and its shim checksum differ;', hashlib.sha256(r).hexdigest()[:16], dst)
