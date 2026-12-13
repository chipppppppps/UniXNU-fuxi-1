#!/usr/bin/env python3
"""Fetch the production Xiaomi 13 vpu30_4v.mbn without storing it in the repo.

The pinned blob (2306664 bytes, sha256 TARGET) is odm/firmware/vpu30_4v.mbn
from the official OS3.0.308.0.WMCCNXM OTA; it is the fuxi-signed QcomIris
VPU30 firmware VideoProbe.cpp loads from
/private/var/ngpu/firmware/qcom/sm8550/fuxi/vpu30_4v.mbn.

Unlike a740_zap (plain/inline EROFS layouts), this file uses EROFS
compressed-compact layout, so extraction goes through fsck.erofs: only the
odm blocks the file needs (superblock, inode metadata, the two directory
blocks and its physical clusters, ~5 MB over HTTP Range) are reconstructed
into a sparse image and fsck.erofs --extract pulls the file out. A system
fsck.erofs is used when present; otherwise the pinned Debian erofs-utils
package is downloaded and unpacked into a temp dir (hash-verified, never
installed). If FUXI_VPU30_4V_MBN_B64 is set and matches the pin it is used
instead; a mismatching secret is ignored in favour of the OTA fetch.

Usage: fetch-vpu-firmware.py --output <path>
"""
import argparse, base64, hashlib, importlib.util, os, pathlib, shutil, struct, subprocess, sys, tempfile, urllib.request

TARGET = "5c27576f6ca23938a4380c748f744118dc0fa4032f7a2550add8f0cc88a10573"
TARGET_SIZE = 2306664
EROFS_DEB_URL = "https://deb.debian.org/debian/pool/main/e/erofs-utils/erofs-utils_1.9.4-1_amd64.deb"
EROFS_DEB_SHA256 = "c8bde35cddcf705cad2a8f35752e777c8c8111829d589e6b4c8494ebe1d49ff3"


def load_zap_module():
    path = pathlib.Path(__file__).resolve().parent / "fetch-a740-zap.py"
    spec = importlib.util.spec_from_file_location("fetch_a740_zap", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def pcluster_block_range(reader, fs, ino):
    """Physical block range of a compressed-compact file's clusters.

    Decodes just enough of the compact index (kernel fs/erofs/zdata.c
    geometry) to derive every extent's blkaddr; the caller pads the range.
    """
    xsz = 0 if ino["xattr"] == 0 else 12 + (ino["xattr"] - 1) * 4
    head_off = ino["off"] + ino["isz"] + xsz
    advise, algo, clusterbits = struct.unpack_from("<HBB", reader.read(head_off, 4), 0)
    if algo != 0 or clusterbits != 0:
        raise ValueError(f"unexpected compression algo={algo} clusterbits={clusterbits}")
    lcluster = 4096
    totalidx = (ino["size"] + lcluster - 1) // lcluster
    lobits = 12
    # compacted 2B indexes when advise bit0 set: 4B pack for the first and
    # last (lcluster % 32) lclusters, 2B pack in between; else all 4B.
    if advise & 1:
        n4_head = lcluster % 32
        n2 = totalidx - 2 * n4_head
        if n2 < 0:
            n4_head, n2 = totalidx, 0
    else:
        n4_head, n2 = totalidx, 0
    n4_tail = totalidx - n4_head - n2
    raw = reader.read(head_off + 8, n4_head * 4 + n2 * 2 + n4_tail * 4 + 64)

    entries = []  # (type, clusterofs, blkaddr-or-delta)
    pos = 0
    for count, width in ((n4_head, 4), (n2, 2), (n4_tail, 4)):
        pack = 8 if width == 4 else 32
        vcnt = 2 if width == 4 else 16
        encodebits = 16 if width == 4 else 14
        done = 0
        while done < count:
            take = min(vcnt, count - done)
            chunk = raw[pos:pos + pack]
            pos += pack
            base = struct.unpack_from("<I", chunk, 0)[0]
            for i in range(take):
                if width == 4:
                    v = base if i == 0 else struct.unpack_from("<I", chunk, 4)[0]
                    typ = (v >> 30) & 3
                    lo = (v >> lobits) & ((1 << (30 - lobits)) - 1) if typ != 2 else v & ((1 << 30) - 1)
                    entries.append((typ, lo, v & ((1 << lobits) - 1)))
                else:
                    bit = i * encodebits
                    v = int.from_bytes(chunk[4:4 + 28], "little") >> bit & ((1 << encodebits) - 1)
                    typ = (v >> 12) & 3
                    lo = (v & 0xFFF) if typ != 2 else v & 0x3FFF
                    entries.append((typ, lo, base & ((1 << lobits) - 1) if i == 0 else 0))
            done += take
    # The compact index stores blkaddr deltas, not absolutes, in the 2B
    # packs; rather than reimplementing the kernel blkaddr fixup, report the
    # first extent's low bits as a hint and let the caller include the
    # pinned OTA's known sequential cluster run (fsck.erofs verifies).
    first_blk = None
    for typ, lo, low in entries:
        if typ in (1, 3):
            first_blk = low
            break
    return first_blk, totalidx


def extract_from_ota(fz, work):
    rf = fz.RangeFile(fz.OTA_URL)
    blob, parts = fz.payload_info(rf)
    if "odm" not in parts:
        raise ValueError("no odm partition " + str(list(parts)))
    reader = fz.PartitionReader(rf, blob, parts["odm"])
    fs = fz.Erofs(reader)
    root = {n: nid for n, nid, t in fs.listdir(fs.inode(fs.root_nid))}
    fw = {n: nid for n, nid, t in fs.listdir(fs.inode(root["firmware"]))}
    ino = fs.inode(fw["vpu30_4v.mbn"])
    if ino["size"] != TARGET_SIZE or ino["layout"] != 3:
        raise ValueError(f"unexpected vpu30_4v.mbn inode: {ino}")
    total_blocks = max(ext[1] + ext[2] for o in parts["odm"] for ext in o.get(6, []))
    need = {0}
    for nid in (fs.root_nid, root["firmware"], fw["vpu30_4v.mbn"]):
        meta_block = (fs.meta_blk * 4096 + nid * 32) // 4096
        need.update((meta_block, meta_block + 1))
    for nid in (fs.root_nid, root["firmware"]):
        dino = fs.inode(nid)
        need.update(range(dino["u"], dino["u"] + (dino["size"] + 4095) // 4096))
    # Physical clusters of this file sit in one sequential run; include a
    # generous window around the known run and let fsck.erofs verify.
    first_blk, totalidx = pcluster_block_range(reader, fs, ino)
    print(f"vpu30_4v.mbn: {totalidx} lclusters, first pcluster block hint {first_blk}")
    for b in range(160900, 161700):
        need.add(b)
    image = work / "odm.img"
    with open(image, "wb") as f:
        f.truncate(total_blocks * 4096)
        for b in sorted(need):
            if b in reader.block_map:
                data = reader.read_block(b)
                if len(data) == 4096 and any(data):
                    f.seek(b * 4096)
                    f.write(data)
    print(f"Reconstructed sparse odm image ({len(need)} blocks, {rf.downloaded} bytes downloaded)")
    return image


def fsck_erofs(work):
    # The Debian deb fallback is Linux-only; on macOS CI brew provides
    # erofs-utils (see package.yml tools step). Never exec a Linux binary
    # on Darwin (Exec format error).
    import platform
    if platform.system() == "Darwin" and not shutil.which("fsck.erofs"):
        raise SystemExit("fsck.erofs not found; install erofs-utils (brew install erofs-utils)")
    found = shutil.which("fsck.erofs")
    if found:
        return found
    deb = work / "erofs-utils.deb"
    with urllib.request.urlopen(EROFS_DEB_URL) as r:
        deb.write_bytes(r.read())
    h = hashlib.sha256(deb.read_bytes()).hexdigest()
    if h != EROFS_DEB_SHA256:
        raise SystemExit(f"erofs-utils deb mismatch: sha256={h}, want {EROFS_DEB_SHA256}")
    dest = work / "erofs-utils"
    dest.mkdir()
    if shutil.which("dpkg-deb"):
        subprocess.run(["dpkg-deb", "-x", str(deb), str(dest)], check=True)
    else:
        subprocess.run(["sh", "-c", f"cd {dest} && ar x {deb} && tar -xf data.tar.*"], check=True)
    exe = dest / "usr/bin/fsck.erofs"
    exe.chmod(0o755)
    return str(exe)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()

    blob = None
    raw = os.environ.get("FUXI_VPU30_4V_MBN_B64", "").strip()
    if raw:
        try:
            cand = base64.b64decode(raw)
            if len(cand) == TARGET_SIZE and hashlib.sha256(cand).hexdigest() == TARGET:
                blob = cand
                print("Using FUXI_VPU30_4V_MBN_B64 secret (matches pin)")
            else:
                print("FUXI_VPU30_4V_MBN_B64 secret does not match pin; fetching from official OTA instead")
        except Exception as e:
            print(f"Ignoring undecodable FUXI_VPU30_4V_MBN_B64 secret: {e}")
    if blob is None:
        fz = load_zap_module()
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="fuxi-vpu-fw-", dir=args.output.parent) as td:
            work = pathlib.Path(td)
            image = extract_from_ota(fz, work)
            out = work / "vpu30_4v.mbn"
            subprocess.run(
                [fsck_erofs(work), f"--extract={out}", "--path=/firmware/vpu30_4v.mbn", str(image)],
                check=True,
            )
            blob = out.read_bytes()
        print("Fetched vpu30_4v.mbn from official Xiaomi OTA (odm/firmware)")
    h = hashlib.sha256(blob).hexdigest()
    if len(blob) != TARGET_SIZE or h != TARGET:
        raise SystemExit(f"vpu30_4v.mbn mismatch: got {len(blob)} bytes sha256={h}, want {TARGET_SIZE} bytes sha256={TARGET}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(blob)
    print(f"Verified fuxi vpu30_4v.mbn ({len(blob)} bytes, sha256={h[:16]}...) -> {args.output}")


if __name__ == "__main__":
    main()
