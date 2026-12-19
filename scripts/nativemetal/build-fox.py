#!/usr/bin/env python3
"""fuxi: build UniXNU/NativeMetal as an iOS 27 arm64e NativeAdrenoMetal bundle (step 1: compile + link)."""
import concurrent.futures, os, subprocess, sys
from pathlib import Path
W = Path(os.environ.get('FUXI_WORK', '/Users/kerfand/UniXNU-Fuxi-iOS27'))
NM = Path(os.environ.get('FUXI_NM_SRC', W / 'work/ref/foxnm'))
NM_IOS = Path(os.environ.get('FUXI_NM_IOS', W / 'work/nm-ios'))
MESA_SRC = Path(os.environ.get('FUXI_MESA_SRC', W / 'UniXNU/.cache/mesa-work'))
MESA_BLD = Path(os.environ.get('FUXI_MESA_BLD', W / 'UniXNU/build/mesa-tu-ios27'))
OUT = Path(os.environ.get('FUXI_NM_OUT', NM_IOS / 'out-fox')); OBJ = OUT / 'obj'; OBJ.mkdir(parents=True, exist_ok=True)
SDK = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
TGT = ['-target', 'arm64e-apple-ios27.0', '-isysroot', SDK]
only = sys.argv[1:]
def run(cmd, log):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if r.returncode: Path(log).write_text(r.stdout + r.stderr)
    return r.returncode
base = ['xcrun', 'clang++', '-std=c++20', *TGT, '-ferror-limit=0', f'-I{NM_IOS}/compat', '-O2', '-g', '-Wno-missing-field-initializers', '-Wno-deprecated-declarations',
        f'-I{NM}/schema/include', f'-I{NM}/cpp/pm4-a740/include', f'-I{NM}/cpp/pm4-a740/third_party/mesa-registers/generated',
        f'-I{NM}/objc/NativeAdrenoMetalV2', f'-I{NM}/cpp/air-to-nir/include']
mesa = ['xcrun', 'clang++', '-std=c++20', *TGT, '-O2', '-g', '-DHAVE_FUNC_ATTRIBUTE_PACKED=1', '-DNM_AIR_HAS_MESA=1', '-DNDEBUG',
        '-DUTIL_ARCH_LITTLE_ENDIAN=1', '-DUTIL_ARCH_BIG_ENDIAN=0', '-DHAVE_PTHREAD=1', '-DHAVE_TIMESPEC_GET=1', '-DHAVE_STRUCT_TIMESPEC=1',
        f'-I{NM}/cpp/air-to-nir/include', f'-I{NM}/cpp/air-to-nir/src']
for s in ('include', 'src', 'src/compiler', 'src/compiler/nir', 'src/freedreno', 'src/freedreno/common', 'src/freedreno/ir3'): mesa += ['-isystem', MESA_SRC / s]
for s in ('src', 'src/compiler', 'src/compiler/nir', 'src/freedreno/ir3', 'src/freedreno/isa'): mesa += ['-isystem', MESA_BLD / s]
jobs = []
for s in ('ib_writer', 'emitter', 'sysmem_3d', 'gmem_a740', 'ubwc_a740', 'descriptors_a740'):
    jobs.append((s, base + ['-c', NM / f'cpp/pm4-a740/src/{s}.cpp', '-o', OBJ / f'pm4_{s}.o']))
for s in ('mtlb_parser', 'bitcode_reader', 'air_metadata', 'air_to_nir', 'ir3_pipeline', 'air_to_nir_cabi', 'air_cache'):
    jobs.append((s, mesa + ['-c', NM / f'cpp/air-to-nir/src/{s}.cpp', '-o', OBJ / f'air_{s}.o']))
jobs.append(('RustPacBoundary', ['xcrun', 'clang', *TGT, '-O2', '-g', '-c', NM / 'objc/NativeAdrenoMetalV2/RustPacBoundary.c', '-o', OBJ / 'RustPacBoundary.o']))
# fuxi: the .mm is compiled from a patched copy (PATCHES below); NMPROBE=1 adds the r359 timing probe.
MM = OUT / 'src/NativeAdrenoMetalV2.mm'; MM.parent.mkdir(parents=True, exist_ok=True)
mm = (NM / 'objc/NativeAdrenoMetalV2/NativeAdrenoMetalV2.mm').read_text()
PATCHES = []
if os.environ.get('NMPROBE') == '1':
    PATCHES.append(("    fputs(line, stderr);\n    fflush(stderr);\n",
                    "    fputs(line, stderr);\n    fflush(stderr);\n    {static std::atomic<uint32_t> sFx{0}; if (sFx.fetch_add(1u) < 600u) os_log(OS_LOG_DEFAULT, \"fuxi-web %{public}s\", line);}\n"))
    PATCHES.append(("// Serializes nm_air_compile() on the device's single NmAirCompiler.",
                    f'#include "{NM_IOS}/fx-probe.inc"\n// Serializes nm_air_compile() on the device\'s single NmAirCompiler.'))
    PATCHES.append(("                nm_ios_report_metadata(mline);\n",
                    "                nm_ios_report_metadata(mline);\n                nm_v2_diag_logf(\"FXCACHE %s dir=%s sys=%s\", mline, cacheDir ? cacheDir : \"-\", sysCacheDir ? sysCacheDir : \"-\");\n"))
    mm = mm.replace("ast = nm_air_compile(st->_airCompiler, &req, &compiled);", "ast = (decltype(ast))fx_air_compile(st->_airCompiler, &req, &compiled);")
    # r372: no slow-submit log any more (it waited on every submit's fence); count the IOSurface planes that take the shadow path.
    PATCHES.append(("    BOOL p0NeedsShadow = nm_v2_plane_needs_shadow((uint64_t)bpr, planeOffsetFromPage);\n",
                    "    BOOL p0NeedsShadow = nm_v2_plane_needs_shadow((uint64_t)bpr, planeOffsetFromPage);\n"
                    "    {static std::atomic<uint32_t> sFxSh{0}, sFxAll{0}; static std::atomic<uint64_t> sFxT{0}; const uint32_t all = ++sFxAll;"
                    " const uint32_t sh = p0NeedsShadow ? ++sFxSh : sFxSh.load(); const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);"
                    " if (now - sFxT.load() > 2000000000ull) {sFxT = now; nm_v2_diag_logf(\"FXSHADOW %u of %u last %lux%lu bpr=%llu off=%llu shadow=%d\", sh, all,"
                    " (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long long)bpr, (unsigned long long)planeOffsetFromPage, (int)p0NeedsShadow);}}\n"))
    # r382: washed-out colours: one line per new (surface fourcc, MTL format, plane), with its centre texel raw.
    PATCHES.append(("    IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);\n\n    if (!surfBase || !planeBase || allocSize == 0 || bpr == 0 || planeHeight == 0) {\n",
                    "    {static std::atomic<uint64_t> sFxK[48]; const uint64_t k = ((uint64_t)surfFourCC << 32) | ((uint64_t)desc.pixelFormat << 4) | (plane << 1) | 1u;"
                    " for (auto &s : sFxK) {uint64_t o = s.load(); if (o == k) break; if (o) continue; if (!s.compare_exchange_strong(o, k)) {if (o == k) break; continue;}"
                    " uint32_t px = 0; const size_t off = (planeHeight / 2) * bpr + ((bpr / 2) & ~(size_t)7); if (planeBase && planeHeight && bpr >= 16 && off + 4 <= allocSize) memcpy(&px, (const uint8_t *)planeBase + off, 4);"
                    " nm_v2_diag_logf(\"FXFMT surf=%c%c%c%c mtl=%lu planes=%lu/%lu %lux%lu usage=0x%lx bpr=%lu px=%08x\", (char)(surfFourCC >> 24), (char)(surfFourCC >> 16), (char)(surfFourCC >> 8), (char)surfFourCC,"
                    " (unsigned long)desc.pixelFormat, (unsigned long)plane, (unsigned long)planeCount, (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.usage, (unsigned long)bpr, px); break;}}\n"
                    "    IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, nullptr);\n\n    if (!surfBase || !planeBase || allocSize == 0 || bpr == 0 || planeHeight == 0) {\n"))
# fuxi r364 fix: backboardd/SpringBoard found no writable shader cache dir (r363-365: no cache dir, every boot recompiled ~200 ms per
# shader, so the UI drew piece by piece); give them one under /private/var/tmp (1777, kept across reboots).
mm += '''
__attribute__((constructor)) static void fuxi_nm_cache_dir(void) {
    const char *pn = getprogname();
    if (!pn || getenv("NATIVE_METAL_CACHE_DIR")) return;
    if (strcmp(pn, "backboardd") && strcmp(pn, "SpringBoard")) {
        /* r404: a sandboxed app keeps its own cache in its container: its sandbox refuses the shared tree, so every launch compiled
         * its shaders again, and compiled shaders written by one app must not be loaded by the system or another app. */
        NSString *home = NSHomeDirectory();
        if ([home containsString:@"/Containers/Data/"])
            setenv("NATIVE_METAL_CACHE_DIR", [home stringByAppendingPathComponent:@"Library/Caches/org.unixnu.metal/NativeAdrenoMetalV2-air-cache"].fileSystemRepresentation, 0);
        return;
    }
    /* r366: as mobile (backboardd, euid 501) /private/var/tmp could not be used (r365: dir=-); r366: org.unixnu.metal/... exists but is not
     * writable for mobile (w=-1); r367: a fresh one could not even be created
     * (sandbox). Kernel patch fuxi-metal-cache-access lets mobile/root use org.unixnu.metal; point both at it. */
    setenv("NATIVE_METAL_CACHE_DIR", "/private/var/mobile/Library/Caches/org.unixnu.metal/NativeAdrenoMetalV2-air-cache", 0);
}
'''
mm += f'\n#include "{NM_IOS}/fx-bgra.inc"\n'   # r376: BGRA framebuffer in backboardd
mm += f'\n#include "{NM_IOS}/fx-backlight.inc"\n'   # r401: CoreBrightness drives the panel (m2v parity)
mm += f'\n#include "{NM_IOS}/fx-als.inc"\n'   # r406: auto-brightness takes the virtual light sensor
mm += f'\n#include "{NM_IOS}/fx-rotate.inc"\n'   # r401: landscape without Apple's rotated textures
mm += f'\n#include "{NM_IOS}/fx-clockquad.inc"\n'   # r413: Weather's globe without 10-bit extended range
# r413 probe: shaders that fail to translate, and the ones of Douyin's video draws, for reading on the Mac
PATCHES.append(("// Wrap raw LLVM/AIR bitcode (BC", f'#include "{NM_IOS}/fx-dump.inc"\n// Wrap raw LLVM/AIR bitcode (BC'))
PATCHES.append(("            nm_v2_diag_logf(\"AIR compile failed fn=%s stage=%lu status=%d linked=%lu detail=%s\",\n",
                "            if (!strcmp(getprogname() ?: \"\", \"Weather\")) fx_dump_air(fn->_metallibData, fn->_name, detail);\n            nm_v2_diag_logf(\"AIR compile failed fn=%s stage=%lu status=%d linked=%lu detail=%s\",\n"))
# r412 probe: inputs of the draws that sample video-sized textures, Douyin and bilibili only
PATCHES.append(("\n@implementation NMV2RenderCommandEncoder\n", f'\n#include "{NM_IOS}/fx-draw.inc"\n@implementation NMV2RenderCommandEncoder\n'))
PATCHES.append(("                   message:@\"draw issued without valid compiled render pipeline state\"];\n        return NO;\n    }\n\n    NmV2DrawBundle bnd{};\n",
                "                   message:@\"draw issued without valid compiled render pipeline state\"];\n        return NO;\n    }\n    fx_draw_probe(self, drawTail);\n\n    NmV2DrawBundle bnd{};\n"))
for a, b in PATCHES:
    assert mm.count(a) == 1, a
    mm = mm.replace(a, b)
if not MM.exists() or MM.read_text() != mm: MM.write_text(mm)
jobs.append(('NativeAdrenoMetalV2', base + ['-fobjc-arc', '-c', MM, '-o', OBJ / 'NativeAdrenoMetalV2.o']))
if only: jobs = [j for j in jobs if j[0] in only]
with concurrent.futures.ThreadPoolExecutor(8) as pool:
    res = list(pool.map(lambda j: (j[0], run(j[1], OUT / f'{j[0]}.log')), jobs))
bad = [n for n, rc in res if rc]
print('compiled', len(res) - len(bad), '/', len(res), 'failed:', bad)
if bad: sys.exit(1)

# ---- link (arm64e PAC: rename callback-taking imports in the Rust archive, then rewrite indirect branches) ----
import shutil
FFI = Path(os.environ.get('FUXI_NM_FFI', W / 'work/nm-target-fox/arm64e-apple-ios/release/libnative_metal_v2_ffi.a'))
PAC_RENAMES = {'_pthread_create': '_nmb_pac_pthread_create', '__tlv_atexit': '_nmb_pac_tlv_atexit', '_atexit': '_nmb_pac_atexit',
               '___cxa_atexit': '_nmb_pac_cxa_atexit', '__dyld_register_func_for_add_image': '_nmb_pac_dyld_register_func_for_add_image',
               '__Unwind_Backtrace': '_nmb_pac_Unwind_Backtrace', '_dlsym': '_nmb_pac_dlsym'}
if os.environ.get('NMPROBE') == '1': PAC_RENAMES.update({'_write': '_fx_write'})   # r382: the profiler's stderr lines to os_log
pac = OUT / 'libnative_metal_v2_ffi_pac.a'
subprocess.run([shutil.which('llvm-objcopy'), *[f'--redefine-sym={a}={b}' for a, b in PAC_RENAMES.items()], FFI, pac], check=True)
MESA_LIBS = ['src/freedreno/ir3/libfreedreno_ir3.a', 'src/freedreno/isa/libir3encode.a', 'src/freedreno/isa/libir3decode.a',
             'src/freedreno/common/libfreedreno_common.a', 'src/compiler/nir/libnir.a', 'src/compiler/isaspec/libisaspec.a',
             'src/compiler/libcompiler.a', 'src/util/libmesa_util.a', 'src/c11/impl/libmesa_util_c11.a', 'src/util/libmesa_util_simd.a',
             'src/util/blake3/libblake3.a']
exe = OUT / 'NativeAdrenoMetal'
r = subprocess.run(['xcrun', 'clang++', *TGT, '-bundle', '-o', exe, *sorted(OBJ.glob('*.o')), pac, *[MESA_BLD / l for l in MESA_LIBS],
                    '-lz', '-lobjc', '-Wl,-dead_strip', '-Wl,-map,' + str(OUT / 'NativeAdrenoMetal.map'),
                    *sum([['-framework', f] for f in ('Foundation', 'Metal', 'IOSurface', 'IOKit', 'OSLog', 'CoreFoundation')], [])],
                   capture_output=True, text=True)
if r.returncode: print(r.stderr[-3000:]); sys.exit(1)
UNIXNU = Path(os.environ.get('FUXI_UNIXNU', W / 'UniXNU'))
subprocess.run([sys.executable, UNIXNU / 'scripts/rust-pac-rewrite.py', exe, OUT / 'NativeAdrenoMetal.map', pac.name], check=True)
subprocess.run(['strip', '-x', exe], check=True)
print('linked', exe, exe.stat().st_size)
