#!/usr/bin/env python3
"""Bind the owned GOP framebuffer and AppleKeyStore backends to the V57AP iOS 27 (24A446) fileset.

The IOMobileFramebufferLegacy and IOSurface ABI (vtable targets and PAC diversities, instance size,
field offsets, original bindings) comes from the verified V57AP fixture legacy-display-24A446-v57ap.json.
Original code is bound at its fixed collection address plus the collection slide; no original
instruction or vtable is modified.
"""
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys

ROOT = Path.cwd().resolve()
DEVICE = Path(os.environ.get('UNIXNU_DEVICE') or Path(__file__).resolve().parents[1]).resolve()
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'kits/XnuPrelink'))

from kernel_target import ARCH, IOS_VERSION, TRIPLE

BUILD = os.environ.get('UNIXNU_IPSW_BUILD') or '24A446'
if ARCH != 'arm64e' or IOS_VERSION.split('.')[0] != '27' or BUILD != '24A446':
    raise SystemExit(f'fuxi legacy display builder supports arm64e iOS 27 (24A446), got {ARCH} {IOS_VERSION} {BUILD}')

OUT = ROOT / 'build/native-legacy-display'
OUT.mkdir(parents=True, exist_ok=True)
ABI_PATH = Path(__file__).resolve().with_name('legacy-display-24A446-v57ap.json')
abi = json.loads(ABI_PATH.read_text())
BASE = abi.get('base_slots', 168)
slide = int(abi['collection_slide'], 16)
slots = [(int(t, 16), int(d, 16)) for t, d in abi['slots']]
D, R = abi['display'], abi['request']


def run(cmd, **kw):
    return subprocess.check_output([str(x) for x in cmd], timeout=300, **kw)


def require(v, why):
    if not v:
        raise SystemExit(why)


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def discriminator(name):
    """clang ptrauth_string_discriminator: SipHash-2-4 with the fixed key, modulo 0xffff, plus one."""
    mask = (1 << 64) - 1
    rotl = lambda x, b: ((x << b) | (x >> (64 - b))) & mask  # noqa: E731
    key = bytes([0xb5, 0xd4, 0xc9, 0xeb, 0x79, 0x10, 0x4a, 0x79, 0x6f, 0xec, 0x8b, 0x1b, 0x42, 0x87, 0x81, 0xd4])
    k0, k1 = struct.unpack('<2Q', key)
    v = [0x736f6d6570736575 ^ k0, 0x646f72616e646f6d ^ k1, 0x6c7967656e657261 ^ k0, 0x7465646279746573 ^ k1]

    def rounds(n):
        for _ in range(n):
            v[0] = (v[0] + v[1]) & mask; v[1] = rotl(v[1], 13) ^ v[0]; v[0] = rotl(v[0], 32)
            v[2] = (v[2] + v[3]) & mask; v[3] = rotl(v[3], 16) ^ v[2]
            v[0] = (v[0] + v[3]) & mask; v[3] = rotl(v[3], 21) ^ v[0]
            v[2] = (v[2] + v[1]) & mask; v[1] = rotl(v[1], 17) ^ v[2]; v[2] = rotl(v[2], 32)

    data = name.encode()
    full = len(data) & ~7
    for i in range(0, full, 8):
        m = struct.unpack_from('<Q', data, i)[0]
        v[3] ^= m; rounds(2); v[0] ^= m
    b = len(data) << 56 & mask
    for i, c in enumerate(data[full:]):
        b |= c << (8 * i)
    v[3] ^= b; rounds(2); v[0] ^= b; v[2] ^= 0xff; rounds(4)
    return (v[0] ^ v[1] ^ v[2] ^ v[3]) % 0xffff + 1


PROTOTYPES = {
    'isMainDisplay': 'bool isMainDisplay()',
    'getDotPitch': 'IOReturn getDotPitch(uint32_t *)',
    'supportedFrameInfo': 'IOReturn supportedFrameInfo(uint32_t,uint32_t *,char *,uint32_t *)=0',
    'getDisplayDimensions': 'void getDisplayDimensions(uint32_t *,uint32_t *)',
    'startHardware': 'bool startHardware()',
    'kickSwapQueue': 'void kickSwapQueue()',
    'completeCurrentSwap': 'void completeCurrentSwap()',
    'validateSwap': 'bool validateSwap(const OriginalLegacySwapRequest *)',
    'getRefreshAttributes': 'bool getRefreshAttributes(uint64_t *,bool)',
    'collectCompletionReports': 'IOReturn collectCompletionReports(uint32_t,void *,uint32_t *,uint32_t)=0',
    'setNotifyTagMaskGated': 'IOReturn setNotifyTagMaskGated(uint32_t,void *,uint32_t)=0',
    'setFrameInfoNotificationState': 'IOReturn setFrameInfoNotificationState(void *,bool)=0',
    'doSwapInfoNotify': 'IOReturn doSwapInfoNotify(void *,const void *)=0',
    'finfoSupportIOSharedQueue': 'bool finfoSupportIOSharedQueue()',
    'applyStateRequest': 'int applyStateRequest(OriginalLegacyStateRequest *,bool)',
    'cancelSwapsAfterTimeout': 'bool cancelSwapsAfterTimeout()',
    'create_default_fb_surface': 'void create_default_fb_surface()',
}

by_slot = {slot: name for name, slot in abi['methods'].items()}
PURE_TARGET = int(abi['pure_target'], 16)
pure = {i for i, (t, _) in enumerate(slots) if t == PURE_TARGET}
renames = []
for base, (name, suffix) in abi['names'].items():
    mangled = f'_ZN25IOMobileFramebufferLegacy{len(name)}{name}{suffix}'
    slot = abi['methods'].get(base) or int(base[len('opaque'):])
    require(discriminator(mangled) == slots[slot][1], f'Reviewed name {name} has the diversity of slot {slot}')
    renames.append(f'#define {base} {name}\n')
leaves = ' '.join(f'LEAF({i})' for i in abi['leaves'])

header = f'''// SPDX-License-Identifier: BSD-2-Clause-Patent
// Opaque ABI storage for the original V57AP iOS 27 (24A446) class, generated from {ABI_PATH.name}.
#pragma once
#include <IOKit/IOService.h>
#include <libkern/libkern.h>
extern "C" OSObject *native_legacy_default_surface_create(OSObject *,uint32_t,uint32_t);
struct OriginalLegacySwapRequest;
struct OriginalLegacyStateRequest {{uint32_t skipRequested,requested,skipPowered,powered;uint8_t changed;uint8_t pad[11];}};
static constexpr unsigned kLegacyVsyncClients={D['vsync_clients']};
static constexpr unsigned kRequestRect0={R['rect0']},kRequestRect1={R['rect1']},kRequestMasks={R['masks']},kRequestOptions={R['options']},kRequestDims={R['dims']},kRequestSurfaces={R['surfaces']},kRequestNext={R['next']};
#define NATIVE_LEGACY_LEAVES(LEAF) {leaves}
#define NATIVE_LEGACY_DEFAULT_SURFACE 1
#define NATIVE_LEGACY_CANCEL_SWAPS 1
#define NATIVE_LEGACY_FRAME_INFO 1
extern "C" void native_legacy_swap_info_dispatch(void *display,void *blob);
static constexpr unsigned kLegacyDefaultSurface={D['default_surface']};
{''.join(renames)}class IOMobileFramebufferLegacy : public IOService {{
 OSDeclareAbstractStructors(IOMobileFramebufferLegacy)
 unsigned char originalPrivate[{abi['instance_size']}-sizeof(IOService)];
public:
 bool installDefaultSurface(uint32_t width,uint32_t height) {{
  auto self=reinterpret_cast<unsigned char *>(this);
  OSObject *root=nullptr,*surface=nullptr;
  memcpy(&surface,self+kLegacyDefaultSurface,sizeof(surface));
  if(surface)return true;
  memcpy(&root,self+{D['surface_root']},sizeof(root));
  if(!root)return false;
  surface=native_legacy_default_surface_create(root,width,height);
  if(!surface)return false;
  memcpy(self+kLegacyDefaultSurface,&surface,sizeof(surface));
  return true;
 }}
 void installBootDimensions(uint32_t width,uint32_t height) {{
  memcpy(reinterpret_cast<unsigned char *>(this)+{D['width']},&width,4);memcpy(reinterpret_cast<unsigned char *>(this)+{D['height']},&height,4);
 }}
 const OriginalLegacySwapRequest *pendingSwapRequest() const {{
  const OriginalLegacySwapRequest *request=nullptr;
  memcpy(&request,reinterpret_cast<const unsigned char *>(this)+{D['head']},sizeof(request));return request;
 }}
 const OriginalLegacySwapRequest *queuedAfter(const OriginalLegacySwapRequest *request) const {{
  if(!request)return nullptr;
  const OriginalLegacySwapRequest *next=nullptr;
  memcpy(&next,reinterpret_cast<const unsigned char *>(request)+kRequestNext,sizeof(next));return next;
 }}
 bool activateOnlyPendingSwap(const OriginalLegacySwapRequest *request) {{
  auto self=reinterpret_cast<unsigned char *>(this);
  auto bytes=reinterpret_cast<const unsigned char *>(request);
  const void *current=nullptr,*head=nullptr,*tail=nullptr,*next=nullptr,*previous=nullptr;
  memcpy(&current,self+{D['current']},8);memcpy(&head,self+{D['head']},8);memcpy(&tail,self+{D['tail']},8);
  if(!request || current || head!=request)return false;
  memcpy(&next,bytes+{R['next']},8);memcpy(&previous,bytes+{R['prev']},8);
  if(previous!=self+{D['head']})return false;
  if(next) {{
   const void *link=self+{D['head']};
   memcpy(const_cast<unsigned char *>(reinterpret_cast<const unsigned char *>(next))+{R['prev']},&link,8);
  }} else if(tail!=bytes+{R['next']})return false;
  memcpy(self+{D['current']},&request,8);
  if(next) {{memcpy(self+{D['head']},&next,8);}}
  else {{const void *empty=nullptr,*emptyTail=self+{D['head']};memcpy(self+{D['head']},&empty,8);memcpy(self+{D['tail']},&emptyTail,8);}}
  return true;
 }}
 void free() override;
 bool init(OSDictionary *properties=nullptr) override;
 IOReturn setProperties(OSObject *) override;
 void systemWillShutdown(IOOptionBits) override;
 IOService *probe(IOService *,SInt32 *) override;
 bool start(IOService *) override;
 void stop(IOService *) override;
 IOWorkLoop *getWorkLoop() const override;
 IOReturn newUserClient(task_t,void *,UInt32,IOUserClient **) override;
 IOReturn setPowerState(unsigned long,IOService *) override;
'''
for i in range(BASE, len(slots)):
    if i in by_slot:
        header += f' virtual {PROTOTYPES[by_slot[i]]};\n'
    elif i in pure:
        header += f' virtual __attribute__((noreturn)) void opaque{i}()=0;\n'
    else:
        header += f' virtual __attribute__((deprecated("Unclassified ABI: never call from source"))) void opaque{i}();\n'
header += f'}};\nstatic_assert(sizeof(IOMobileFramebufferLegacy)=={abi["instance_size"]},"Actual original instance extent");\n'
def adapt_fuxi_legacy_display(source):
    """Generalize SM8550 DPU 9.2 direct scanout in NativeLegacyDisplay.cpp for auto-discovery
    (single/multi-pipe VIG/DMA, CTL 0..3, dynamic boot IOVA/stride, video and command-mode
    CTL_FLUSH / CTL_START self-test) without modifying the upstream GopFramebuffer submodule.
    """
    replacements = [
        (
            'extern "C" {volatile uint32_t native_legacy_direct[14]; volatile uint64_t native_legacy_last_display_wait;}',
            'extern "C" {volatile uint32_t native_legacy_direct[14]; volatile uint64_t native_legacy_last_display_wait;}\n'
            '// Auto-discovered SM8550 DPU 9.2 direct-scanout hardware state for diagnostics:\n'
            '// [0] status (0=off, 1=active flush-only, 2=active ctl-start, 0xdead000n=refused),\n'
            '// [1] mdpVersion, [2] pipeCount, [3] pipe0Base, [4] pipe1Base, [5] flushMask,\n'
            '// [6] ctlBase, [7] ctlTop, [8] ctlIntfActive, [9] ctlPipeActive,\n'
            '// [10] bootIova, [11] bootStride, [12] pipe0SrcSize, [13] pipe0Format,\n'
            '// [14] (intf1TimingEn&1) | ((intf1TearEn&1)<<8) | ((intf1AutoRef>>31)<<16) | ((intf2TimingEn&1)<<24),\n'
            '// [15] selfTestLatchUs.\n'
            'extern "C" {volatile uint32_t native_dpu_direct_info[16];}',
        ),
        (
            '        if(!directBoot && mdp && directSlots[entry].iova && mdp[(kVig[0]+0x14)/4]==directSlots[entry].iova)\n'
            '            return "VIG0 active IOVA scans the page";',
            '        if(!directBoot && mdp && directPipeCount && directSlots[entry].iova &&\n'
            '           mdp[(directPipes[0]+0x14)/4]==directSlots[entry].iova+directPipeOffsets[0])\n'
            '            return "active pipe IOVA scans the page";',
        ),
        (
            '    bool directOn=false,directBoot=true;',
            '    bool directOn=false,directBoot=true,directNeedStart=false,directScaleNeeded=false,directScaledActive=false;',
        ),
        (
            '    static constexpr uint32_t kVig[2]={0x4000,0x6000},kCtlFlush=0x15018,kBootIova=0xb8000000U,kBootStride=0x2fa0;',
            '    static constexpr unsigned kMaxDirectPipes=4;\n'
            '    uint32_t directPipes[kMaxDirectPipes]={0x4000,0x6000,0,0};\n'
            '    uint32_t directPipeOffsets[kMaxDirectPipes]={0,0,0,0};\n'
            '    unsigned directPipeCount=0;\n'
            '    uint32_t directCtlBase=0x15000,directCtlFlush=0x15018,directCtlStart=0x1501c,directFlushMask=0x3;\n'
            '    uint32_t directBootIova=0xb8000000U,directBootStride=0x2fa0;\n'
            '    uint32_t directBootW,directBootH,directCanvasW,directCanvasH,directPipe0Fmt,directScalerVer;\n'
            '    uint32_t directBootSrcSize,directBootSrcXy,directBootOutSize,directBootOutXy,directBootOpMode,directBootScalerOpMode;\n'
            '    uint32_t directBootPe[9];\n'
            '    void programDirectScale(bool enable) {\n'
            '        if(!directScaleNeeded || !mdp || directPipeCount!=1 || directPipes[0]<0x4000u || directPipes[0]>0x0a000u)return;\n'
            '        if(enable==directScaledActive)return;\n'
            '        const uint32_t p0=directPipes[0];\n'
            '        const uint32_t sOff=p0+0xa00u;\n'
            '        static constexpr uint32_t kPeOff[9]={0x100u,0x104u,0x108u,0x110u,0x114u,0x118u,0x120u,0x124u,0x128u};\n'
            '        if(enable) {\n'
            '            const uint32_t srcPacked=(directCanvasH<<16)|directCanvasW;\n'
            '            const uint32_t dstPacked=(directBootH<<16)|directBootW;\n'
            '            const uint32_t stepX=uint32_t(((uint64_t)directCanvasW<<21)/directBootW)&0xffffffu;\n'
            '            const uint32_t stepY=uint32_t(((uint64_t)directCanvasH<<21)/directBootH)&0xffffffu;\n'
            '            // SM8550 DPU 9.0 VIG QSEED3 v3.2 (QSEED4): preload H=4 V=2, bilinear filter (DPU_SCALE_BIL=3),\n'
            '            // alpha bilinear (DPU_SCALE_ALPHA_BIL=1), 8-bit non-DX flag (BIT 14 when fmt bit 14 is 0).\n'
            '            const uint32_t preload=(4u<<0)|(2u<<8)|(4u<<16)|(2u<<24);\n'
            '            uint32_t qOp=1u|(3u<<16)|(1u<<31);\n'
            '            if(!(directPipe0Fmt&(1u<<14)))qOp|=(1u<<14);\n'
            '            if(directPipe0Fmt&(1u<<8))qOp|=(1u<<10)|(1u<<29);\n'
            '            mdp[(p0+0x00u)/4]=srcPacked;\n'
            '            mdp[(p0+0x08u)/4]=0u;\n'
            '            mdp[(p0+0x0cu)/4]=dstPacked;\n'
            '            mdp[(p0+0x10u)/4]=0u;\n'
            '            mdp[(p0+0x38u)/4]=directBootOpMode|(1u<<31);\n'
            '            mdp[(p0+0x100u)/4]=0u;mdp[(p0+0x104u)/4]=0u;mdp[(p0+0x108u)/4]=srcPacked;\n'
            '            mdp[(p0+0x110u)/4]=0u;mdp[(p0+0x114u)/4]=0u;mdp[(p0+0x118u)/4]=srcPacked;\n'
            '            mdp[(p0+0x120u)/4]=0u;mdp[(p0+0x124u)/4]=0u;mdp[(p0+0x128u)/4]=srcPacked;\n'
            '            mdp[(sOff+0x90u)/4]=0u;mdp[(sOff+0x94u)/4]=0u;\n'
            '            mdp[(sOff+0x98u)/4]=0u;mdp[(sOff+0x9cu)/4]=0u;\n'
            '            mdp[(sOff+0x10u)/4]=stepX;mdp[(sOff+0x14u)/4]=stepY;\n'
            '            mdp[(sOff+0x18u)/4]=stepX;mdp[(sOff+0x1cu)/4]=stepY;\n'
            '            mdp[(sOff+0x20u)/4]=preload;\n'
            '            mdp[(sOff+0x40u)/4]=srcPacked;\n'
            '            mdp[(sOff+0x44u)/4]=srcPacked;\n'
            '            mdp[(sOff+0x48u)/4]=dstPacked;\n'
            '            mdp[(sOff+0x04u)/4]=qOp;\n'
            '            directScaledActive=true;\n'
            '        } else {\n'
            '            mdp[(p0+0x00u)/4]=directBootSrcSize;\n'
            '            mdp[(p0+0x08u)/4]=directBootSrcXy;\n'
            '            mdp[(p0+0x0cu)/4]=directBootOutSize;\n'
            '            mdp[(p0+0x10u)/4]=directBootOutXy;\n'
            '            mdp[(p0+0x38u)/4]=directBootOpMode;\n'
            '            for(unsigned k=0;k<9;++k)mdp[(p0+kPeOff[k])/4]=directBootPe[k];\n'
            '            mdp[(sOff+0x04u)/4]=directBootScalerOpMode;\n'
            '            directScaledActive=false;\n'
            '        }\n'
            '    }',
        ),
        (
            '    void startDirect() {\n'
            '        unsigned mode=0;PE_parse_boot_argn("dpu-scanout",&mode,sizeof(mode));\n'
            '        if(mode<2 || !&native_ufs_dpu_map || !&native_ufs_dpu_state || !(native_ufs_dpu_state>>31) || !primary)return;\n'
            '        IODeviceMemory *memory=IODeviceMemory::withRange(0xae01000,0x8f000);\n'
            '        mdpMap=memory?memory->map(kIOMapAnywhere|kIOMapInhibitCache):nullptr;\n'
            '        if(memory)memory->release();\n'
            '        directPages=static_cast<uint64_t *>(IOMallocData(8192*sizeof(uint64_t)));\n'
            '        IOWorkLoop *loop=getWorkLoop();\n'
            '        latchTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::latchFired):nullptr;\n'
            '        fenceTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::fenceFired):nullptr;\n'
            '        const bool addedFence=fenceTimer && loop && loop->addEventSource(fenceTimer)==kIOReturnSuccess;\n'
            '        const bool addedLatch=addedFence && latchTimer && loop->addEventSource(latchTimer)==kIOReturnSuccess;\n'
            '        if(!mdpMap || !directPages || !addedLatch) {\n'
            '            if(addedLatch)loop->removeEventSource(latchTimer);\n'
            '            if(addedFence)loop->removeEventSource(fenceTimer);\n'
            '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
            '            if(directPages){IOFreeData(directPages,8192*sizeof(uint64_t));directPages=nullptr;}\n'
            '            return;\n'
            '        }\n'
            '        mdp=reinterpret_cast<volatile uint32_t *>(mdpMap->getVirtualAddress());',
            '    void startDirect() {\n'
            '        unsigned mode=0;PE_parse_boot_argn("dpu-scanout",&mode,sizeof(mode));\n'
            '        if(mode<2 || !&native_ufs_dpu_map || !&native_ufs_dpu_state || !(native_ufs_dpu_state>>31) || !primary)return;\n'
            '        PE_Video video={};\n'
            '        if(PE_current_console(&video) || !video.v_baseAddr || video.v_baseAddr>0xffffffffull ||\n'
            '           !video.v_rowBytes || video.v_rowBytes>0xffffull || !video.v_height) {\n'
            '            native_dpu_direct_info[0]=0xdead0001u;\n'
            '            return;\n'
            '        }\n'
            '        IODeviceMemory *memory=IODeviceMemory::withRange(0xae01000,0x8f000);\n'
            '        mdpMap=memory?memory->map(kIOMapAnywhere|kIOMapInhibitCache):nullptr;\n'
            '        if(memory)memory->release();\n'
            '        directPages=static_cast<uint64_t *>(IOMallocData(8192*sizeof(uint64_t)));\n'
            '        IOWorkLoop *loop=getWorkLoop();\n'
            '        latchTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::latchFired):nullptr;\n'
            '        fenceTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::fenceFired):nullptr;\n'
            '        const bool addedFence=fenceTimer && loop && loop->addEventSource(fenceTimer)==kIOReturnSuccess;\n'
            '        const bool addedLatch=addedFence && latchTimer && loop->addEventSource(latchTimer)==kIOReturnSuccess;\n'
            '        if(!mdpMap || !directPages || !addedLatch) {\n'
            '            if(addedLatch)loop->removeEventSource(latchTimer);\n'
            '            if(addedFence)loop->removeEventSource(fenceTimer);\n'
            '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
            '            if(directPages){IOFreeData(directPages,8192*sizeof(uint64_t));directPages=nullptr;}\n'
            '            native_dpu_direct_info[0]=0xdead0002u;\n'
            '            return;\n'
            '        }\n'
            '        mdp=reinterpret_cast<volatile uint32_t *>(mdpMap->getVirtualAddress());\n'
            '        directBootIova=uint32_t(video.v_baseAddr);\n'
            '        directBootStride=uint32_t(video.v_rowBytes);\n'
            '        const uint64_t bootBytes=video.v_rowBytes*video.v_height;\n'
            '        struct PipeDesc { uint32_t base, flushBit; };\n'
            '        static constexpr PipeDesc kAllPipes[10]={\n'
            '            {0x04000u, 1u<<0}, {0x06000u, 1u<<1}, {0x08000u, 1u<<2}, {0x0a000u, 1u<<3},\n'
            '            {0x24000u, 1u<<11}, {0x26000u, 1u<<12}, {0x28000u, 1u<<24}, {0x2a000u, 1u<<25},\n'
            '            {0x2c000u, 1u<<13}, {0x2e000u, 1u<<14},\n'
            '        };\n'
            '        directPipeCount=0;\n'
            '        directFlushMask=0;\n'
            '        uint32_t pipe0SrcSize=0,pipe0Fmt=0;\n'
            '        for(const PipeDesc &p:kAllPipes) {\n'
            '            const uint32_t srcSize=mdp[(p.base+0x00u)/4];\n'
            '            const uint32_t src0=mdp[(p.base+0x14u)/4];\n'
            '            const uint32_t fmt=mdp[(p.base+0x30u)/4];\n'
            '            if(!srcSize || src0<directBootIova || uint64_t(src0-directBootIova)>=bootBytes)continue;\n'
            '            if(directPipeCount<kMaxDirectPipes) {\n'
            '                directPipes[directPipeCount]=p.base;\n'
            '                directPipeOffsets[directPipeCount]=src0-directBootIova;\n'
            '                if(directPipeCount==0){pipe0SrcSize=srcSize;pipe0Fmt=fmt;}\n'
            '                ++directPipeCount;\n'
            '                directFlushMask|=p.flushBit;\n'
            '            }\n'
            '        }\n'
            '        directCtlBase=0x15000u;\n'
            '        uint32_t ctlTop=0,ctlIntfActive=0,ctlPipeActive=0;\n'
            '        for(unsigned c=0;c<4;++c) {\n'
            '            const uint32_t base=0x15000u+c*0x1000u;\n'
            '            const uint32_t intfActive=mdp[(base+0xf4u)/4];\n'
            '            if(intfActive) {\n'
            '                directCtlBase=base;\n'
            '                ctlTop=mdp[(base+0x14u)/4];\n'
            '                ctlIntfActive=intfActive;\n'
            '                ctlPipeActive=mdp[(base+0x12cu)/4];\n'
            '                break;\n'
            '            }\n'
            '        }\n'
            '        if(!ctlIntfActive) {\n'
            '            ctlTop=mdp[(directCtlBase+0x14u)/4];\n'
            '            ctlPipeActive=mdp[(directCtlBase+0x12cu)/4];\n'
            '        }\n'
            '        directCtlFlush=directCtlBase+0x18u;\n'
            '        directCtlStart=directCtlBase+0x1cu;\n'
            '        const uint32_t intf1Timing=mdp[(0x35000u+0x00u)/4];\n'
            '        const uint32_t intf1Tear=mdp[(0x35000u+0x284u)/4];\n'
            '        const uint32_t intf1Auto=mdp[(0x35000u+0x2b4u)/4];\n'
            '        const uint32_t intf2Timing=mdp[(0x36000u+0x00u)/4];\n'
            '        native_dpu_direct_info[1]=mdp[0];\n'
            '        native_dpu_direct_info[2]=directPipeCount;\n'
            '        native_dpu_direct_info[3]=directPipeCount>0?directPipes[0]:0;\n'
            '        native_dpu_direct_info[4]=directPipeCount>1?directPipes[1]:0;\n'
            '        native_dpu_direct_info[5]=directFlushMask;\n'
            '        native_dpu_direct_info[6]=directCtlBase;\n'
            '        native_dpu_direct_info[7]=ctlTop;\n'
            '        native_dpu_direct_info[8]=ctlIntfActive;\n'
            '        native_dpu_direct_info[9]=ctlPipeActive;\n'
            '        native_dpu_direct_info[10]=directBootIova;\n'
            '        native_dpu_direct_info[11]=directBootStride;\n'
            '        native_dpu_direct_info[12]=pipe0SrcSize;\n'
            '        native_dpu_direct_info[13]=pipe0Fmt;\n'
            '        native_dpu_direct_info[14]=(intf1Timing&1u)|((intf1Tear&1u)<<8)|((intf1Auto>>31)<<16)|((intf2Timing&1u)<<24);\n'
            '        if(!directPipeCount || !directFlushMask) {\n'
            '            IOLog("NativeLegacyDisplay: dpu-direct refused (no active pipe scanning 0x%x, mdp=0x%x ctl=0x%x top=0x%x intf=0x%x)\\n",\n'
            '                  directBootIova,mdp[0],directCtlBase,ctlTop,ctlIntfActive);\n'
            '            loop->removeEventSource(fenceTimer);loop->removeEventSource(latchTimer);\n'
            '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
            '            IOFreeData(directPages,8192*sizeof(uint64_t));directPages=nullptr;mdp=nullptr;\n'
            '            native_dpu_direct_info[0]=0xdead0003u;\n'
            '            return;\n'
            '        }\n'
            '        directNeedStart=false;\n'
            '        for(unsigned i=0;i<directPipeCount;++i) {\n'
            '            mdp[(directPipes[i]+0x14u)/4]=directBootIova+directPipeOffsets[i];\n'
            '            mdp[(directPipes[i]+0x24u)/4]=directBootStride&0xffffu;\n'
            '        }\n'
            '        __asm__ volatile("dsb sy" ::: "memory");\n'
            '        mdp[directCtlFlush/4]=directFlushMask;\n'
            '        __asm__ volatile("dsb sy" ::: "memory");\n'
            '        auto waitFlushClear=[&]() -> uint32_t {\n'
            '            const uint64_t t0=mach_absolute_time();\n'
            '            for(unsigned spin=0;spin<800;++spin) {\n'
            '                if(!(mdp[directCtlFlush/4]&directFlushMask)) {\n'
            '                    uint64_t ns=0;\n'
            '                    absolutetime_to_nanoseconds(mach_absolute_time()-t0,&ns);\n'
            '                    return uint32_t(ns/1000);\n'
            '                }\n'
            '                IODelay(50);\n'
            '            }\n'
            '            return 0xffffffffu;\n'
            '        };\n'
            '        uint32_t latchedUs=waitFlushClear();\n'
            '        if(latchedUs==0xffffffffu) {\n'
            '            mdp[directCtlStart/4]=1u;\n'
            '            __asm__ volatile("dsb sy" ::: "memory");\n'
            '            latchedUs=waitFlushClear();\n'
            '            if(latchedUs!=0xffffffffu)directNeedStart=true;\n'
            '        }\n'
            '        native_dpu_direct_info[15]=latchedUs;\n'
            '        if(latchedUs==0xffffffffu) {\n'
            '            IOLog("NativeLegacyDisplay: dpu-direct refused (latch timeout, pipes=%u mask=0x%x ctl=0x%x top=0x%x flush=0x%x intf=0x%x tear=%u auto=0x%x)\\n",\n'
            '                  directPipeCount,directFlushMask,directCtlBase,ctlTop,mdp[directCtlFlush/4],ctlIntfActive,intf1Tear&1u,intf1Auto);\n'
            '            loop->removeEventSource(fenceTimer);loop->removeEventSource(latchTimer);\n'
            '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
            '            IOFreeData(directPages,8192*sizeof(uint64_t));directPages=nullptr;mdp=nullptr;\n'
            '            native_dpu_direct_info[0]=0xdead0004u;\n'
            '            return;\n'
            '        }\n'
            '        directBootW=uint32_t(video.v_width);\n'
            '        directBootH=uint32_t(video.v_height);\n'
            '        directCanvasW=directBootW;directCanvasH=directBootH;\n'
            '        getDisplayDimensions(&directCanvasW,&directCanvasH);\n'
            '        directPipe0Fmt=pipe0Fmt;\n'
            '        directScaleNeeded=(directCanvasW!=directBootW || directCanvasH!=directBootH);\n'
            '        directScaledActive=false;\n'
            '        directScalerVer=0;\n'
            '        const bool pipe0IsVig=(directPipeCount==1 && directPipes[0]>=0x4000u && directPipes[0]<=0x0a000u);\n'
            '        if(pipe0IsVig) {\n'
            '            const uint32_t p0=directPipes[0];\n'
            '            directBootSrcSize=mdp[(p0+0x00u)/4];\n'
            '            directBootSrcXy=mdp[(p0+0x08u)/4];\n'
            '            directBootOutSize=mdp[(p0+0x0cu)/4];\n'
            '            directBootOutXy=mdp[(p0+0x10u)/4];\n'
            '            directBootOpMode=mdp[(p0+0x38u)/4];\n'
            '            static constexpr uint32_t kPeOff[9]={0x100u,0x104u,0x108u,0x110u,0x114u,0x118u,0x120u,0x124u,0x128u};\n'
            '            for(unsigned k=0;k<9;++k)directBootPe[k]=mdp[(p0+kPeOff[k])/4];\n'
            '            directScalerVer=mdp[(p0+0xa00u)/4];\n'
            '            directBootScalerOpMode=mdp[(p0+0xa04u)/4];\n'
            '        }\n'
            '        if(directScaleNeeded && !pipe0IsVig) {\n'
            '            IOLog("NativeLegacyDisplay: dpu-direct refused (scale %ux%u->%ux%u requires single VIG pipe, got %u/0x%x)\\n",\n'
            '                  directCanvasW,directCanvasH,directBootW,directBootH,directPipeCount,directPipes[0]);\n'
            '            loop->removeEventSource(fenceTimer);loop->removeEventSource(latchTimer);\n'
            '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
            '            IOFreeData(directPages,8192*sizeof(uint64_t));directPages=nullptr;mdp=nullptr;\n'
            '            native_dpu_direct_info[0]=0xdead0005u;\n'
            '            return;\n'
            '        }\n'
            '        native_dpu_direct_info[0]=directNeedStart?2u:1u;\n'
            '        IOLog("NativeLegacyDisplay: dpu-direct active (%s, latch=%uus, pipes=%u[0x%x,0x%x] mask=0x%x ctl=0x%x top=0x%x boot=0x%x/%u intf1=%u/%u/%u scale=%ux%u->%ux%u qseed=0x%x op=0x%x/%x)\\n",\n'
            '              directNeedStart?"cmd-start":"flush-only",latchedUs,directPipeCount,directPipes[0],\n'
            '              directPipeCount>1?directPipes[1]:0,directFlushMask,directCtlBase,ctlTop,directBootIova,directBootStride,\n'
            '              intf1Timing&1u,intf1Tear&1u,intf1Auto>>31,directCanvasW,directCanvasH,directBootW,directBootH,\n'
            '              directScalerVer,directBootOpMode,directBootScalerOpMode);',
        ),
        (
            '        for(uint32_t vig:kVig){mdp[(vig+0x14)/4]=iova;mdp[(vig+0x24)/4]=stride&0xffff;}\n'
            '        __asm__ volatile("dsb sy" ::: "memory");\n'
            '        mdp[kCtlFlush/4]=0x3;\n'
            '        __asm__ volatile("dsb sy" ::: "memory");',
            '        programDirectScale(iova!=directBootIova);\n'
            '        for(unsigned i=0;i<directPipeCount;++i) {\n'
            '            mdp[(directPipes[i]+0x14u)/4]=iova+directPipeOffsets[i];\n'
            '            mdp[(directPipes[i]+0x24u)/4]=stride&0xffffu;\n'
            '        }\n'
            '        __asm__ volatile("dsb sy" ::: "memory");\n'
            '        mdp[directCtlFlush/4]=directFlushMask;\n'
            '        __asm__ volatile("dsb sy" ::: "memory");\n'
            '        if(directNeedStart) {\n'
            '            mdp[directCtlStart/4]=1u;\n'
            '            __asm__ volatile("dsb sy" ::: "memory");\n'
            '        }',
        ),
        (
            '        const uint32_t flush=mdp[kCtlFlush/4];\n'
            '        bool pending=(flush&0x3)!=0;',
            '        const uint32_t flush=mdp[directCtlFlush/4];\n'
            '        bool pending=(flush&directFlushMask)!=0;',
        ),
        (
            '        flip(kBootIova,kBootStride);directBoot=true;shownSlot=-1;',
            '        flip(directBootIova,directBootStride);directBoot=true;shownSlot=-1;',
        ),
        (
            '        struct BeginArgs {\n'
            '            NativeLegacyDisplay *display;\n'
            '            IOMemoryDescriptor *source;\n'
            '            IOMemoryMap *bootMap;\n'
            '            uint32_t width,height,srcStride,dstRowBytes;\n'
            '            bool ok;\n'
            '        } args={this,nullptr,nullptr,0,0,0,0,false};\n'
            '        auto beginAction=[](OSObject *,void *a0,void *,void *,void *)->IOReturn {\n'
            '            auto *a=static_cast<BeginArgs *>(a0);\n'
            '            NativeLegacyDisplay *d=a->display;\n'
            '            if(!d->directOn || d->directBoot || d->shownSlot<0 || !d->bootMapping || !d->shownStride)return kIOReturnSuccess;\n'
            '            IOMemoryDescriptor *source=d->directSlots[d->shownSlot].memory;\n'
            '            PE_Video video={};uint32_t width=0,height=0;d->getDisplayDimensions(&width,&height);\n'
            '            if(!source || PE_current_console(&video) || video.v_baseAddr!=d->bootMapping->getPhysicalAddress() ||\n'
            '               video.v_width!=width || video.v_height!=height || video.v_rowBytes<uint64_t(width)*4)return kIOReturnSuccess;\n'
            '            if(!d->snapshotPin.begin(d->shownSlot,source))return kIOReturnSuccess;\n'
            '            source->retain();\n'
            '            d->bootMapping->retain();\n'
            '            a->source=source;\n'
            '            a->bootMap=d->bootMapping;\n'
            '            a->width=width;\n'
            '            a->height=height;\n'
            '            a->srcStride=d->shownStride;\n'
            '            a->dstRowBytes=uint32_t(video.v_rowBytes);\n'
            '            a->ok=true;\n'
            '            return kIOReturnSuccess;\n'
            '        };\n'
            '        loop->runAction(beginAction,this,&args);\n'
            '        if(!args.ok)return;\n'
            '        uint8_t *out=reinterpret_cast<uint8_t *>(args.bootMap->getVirtualAddress());\n'
            '        const uint64_t outLen=args.bootMap->getLength();\n'
            '        const uint64_t rowBytes=uint64_t(args.width)*4;\n'
            '        for(uint32_t y=0;y<args.height && uint64_t(y+1)*args.dstRowBytes<=outLen;++y)\n'
            '            if(args.source->readBytes(uint64_t(y)*args.srcStride,out+uint64_t(y)*args.dstRowBytes,rowBytes)!=rowBytes)break;',
            '        struct BeginArgs {\n'
            '            NativeLegacyDisplay *display;\n'
            '            IOMemoryDescriptor *source;\n'
            '            IOMemoryMap *bootMap;\n'
            '            uint32_t width,height,dstWidth,dstHeight,srcStride,dstRowBytes;\n'
            '            bool ok;\n'
            '        } args={this,nullptr,nullptr,0,0,0,0,0,0,false};\n'
            '        auto beginAction=[](OSObject *,void *a0,void *,void *,void *)->IOReturn {\n'
            '            auto *a=static_cast<BeginArgs *>(a0);\n'
            '            NativeLegacyDisplay *d=a->display;\n'
            '            if(!d->directOn || d->directBoot || d->shownSlot<0 || !d->bootMapping || !d->shownStride)return kIOReturnSuccess;\n'
            '            IOMemoryDescriptor *source=d->directSlots[d->shownSlot].memory;\n'
            '            PE_Video video={};uint32_t width=0,height=0;d->getDisplayDimensions(&width,&height);\n'
            '            if(!source || PE_current_console(&video) || video.v_baseAddr!=d->bootMapping->getPhysicalAddress() ||\n'
            '               !width || !height || !video.v_width || !video.v_height || video.v_rowBytes<uint64_t(video.v_width)*4)return kIOReturnSuccess;\n'
            '            if(!d->snapshotPin.begin(d->shownSlot,source))return kIOReturnSuccess;\n'
            '            source->retain();\n'
            '            d->bootMapping->retain();\n'
            '            a->source=source;\n'
            '            a->bootMap=d->bootMapping;\n'
            '            a->width=width;\n'
            '            a->height=height;\n'
            '            a->dstWidth=uint32_t(video.v_width);\n'
            '            a->dstHeight=uint32_t(video.v_height);\n'
            '            a->srcStride=d->shownStride;\n'
            '            a->dstRowBytes=uint32_t(video.v_rowBytes);\n'
            '            a->ok=true;\n'
            '            return kIOReturnSuccess;\n'
            '        };\n'
            '        loop->runAction(beginAction,this,&args);\n'
            '        if(!args.ok)return;\n'
            '        uint8_t *out=reinterpret_cast<uint8_t *>(args.bootMap->getVirtualAddress());\n'
            '        const uint64_t outLen=args.bootMap->getLength();\n'
            '        if(args.width==args.dstWidth && args.height==args.dstHeight) {\n'
            '            const uint64_t rowBytes=uint64_t(args.width)*4;\n'
            '            for(uint32_t y=0;y<args.height && uint64_t(y+1)*args.dstRowBytes<=outLen;++y)\n'
            '                if(args.source->readBytes(uint64_t(y)*args.srcStride,out+uint64_t(y)*args.dstRowBytes,rowBytes)!=rowBytes)break;\n'
            '        } else if(args.width<=2048) {\n'
            '            static uint32_t snapRow[2048];\n'
            '            const uint64_t srcRowBytes=uint64_t(args.width)*4;\n'
            '            for(uint32_t y=0;y<args.dstHeight && uint64_t(y+1)*args.dstRowBytes<=outLen;++y) {\n'
            '                const uint32_t sy=uint32_t((uint64_t)y*args.height/args.dstHeight);\n'
            '                if(args.source->readBytes(uint64_t(sy)*args.srcStride,snapRow,srcRowBytes)!=srcRowBytes)break;\n'
            '                volatile uint32_t *dst=reinterpret_cast<volatile uint32_t *>(out+uint64_t(y)*args.dstRowBytes);\n'
            '                for(uint32_t x=0;x<args.dstWidth;++x)dst[x]=snapRow[(uint64_t)x*args.width/args.dstWidth];\n'
            '            }\n'
            '        }',
        ),
        (
            '        if(!surface) {\n'
            '            // Validated blank swap (all layers disabled over black): solid-fill the actual GOP.\n'
            '            PE_Video blank={};\n'
            '            uint32_t bw=0,bh=0;getDisplayDimensions(&bw,&bh);\n'
            '            uint64_t blankLength=(uint64_t)bw*bh*4;\n'
            '            if(PE_current_console(&blank) || blank.v_baseAddr!=bootMapping->getPhysicalAddress() ||\n'
            '               blank.v_width!=bw || blank.v_height!=bh || blank.v_depth!=32 || blank.v_rotate ||\n'
            '               !native_legacy_surface_bounds(bw,bh,blank.v_rowBytes,bootMapping->getLength(),bootMapping->getLength())) {\n'
            '                native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;\n'
            '            }\n'
            '            if(snapshotPin.deferFallbackKickIfActive())return;\n'
            '            if(!native_legacy_prepare_scanout()) {native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;}\n'
            '            directToBoot();\n'
            '            noteScanTaken(request,&scanBlank);\n'
            '            if(!native_legacy_fill_pixels(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),\n'
            '                bootMapping->getLength(),blank.v_rowBytes,bw,bh,0xff000000U)) {',
            '        if(!surface) {\n'
            '            // Validated blank swap (all layers disabled over black): solid-fill the actual physical GOP.\n'
            '            PE_Video blank={};\n'
            '            if(PE_current_console(&blank) || blank.v_baseAddr!=bootMapping->getPhysicalAddress() ||\n'
            '               !blank.v_width || !blank.v_height || blank.v_depth!=32 || blank.v_rotate ||\n'
            '               !native_legacy_surface_bounds((uint32_t)blank.v_width,(uint32_t)blank.v_height,blank.v_rowBytes,bootMapping->getLength(),bootMapping->getLength())) {\n'
            '                native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;\n'
            '            }\n'
            '            const uint32_t bw=(uint32_t)blank.v_width,bh=(uint32_t)blank.v_height;\n'
            '            const uint64_t blankLength=(uint64_t)bw*bh*4;\n'
            '            if(snapshotPin.deferFallbackKickIfActive())return;\n'
            '            if(!native_legacy_prepare_scanout()) {native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;}\n'
            '            directToBoot();\n'
            '            noteScanTaken(request,&scanBlank);\n'
            '            if(!native_legacy_fill_pixels(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),\n'
            '                bootMapping->getLength(),blank.v_rowBytes,bw,bh,0xff000000U)) {',
        ),
        ('           video.v_width!=width || video.v_height!=height || video.v_depth!=32 || video.v_rotate ||\n           !native_legacy_surface_bounds(width,height,video.v_rowBytes,bootMapping->getLength(),bootMapping->getLength())) {\n            native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;\n        }',
            '           !video.v_width || !video.v_height || video.v_depth!=32 || video.v_rotate ||\n           !native_legacy_surface_bounds((uint32_t)video.v_width,(uint32_t)video.v_height,video.v_rowBytes,bootMapping->getLength(),bootMapping->getLength())) {\n            native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;\n        }'),
        ('        if(nativeFull && !gpuBypass && native_legacy_gpu_offer(this,memory,sourceStride,width,height,half?halfOfferFormat():NGP_BGRX8888)) {',
            '        if(nativeFull && !gpuBypass && video.v_width==width && video.v_height==height && native_legacy_gpu_offer(this,memory,sourceStride,width,height,half?halfOfferFormat():NGP_BGRX8888)) {'),
        (
            '        if(half) {\n'
            '            if(!native_legacy_prepare_scanout()) {OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;}\n'
            '            uint64_t copyStart;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyStart));\n'
            '            if(!convertHalfRows(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),bootMapping->getLength(),video.v_rowBytes,\n'
            '                reinterpret_cast<const void *>(source->getVirtualAddress()),source->getLength(),sourceStride,width,height)) {\n'
            '                OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnBadArgument,request,0);return;\n'
            '            }\n'
            '            __asm__ volatile("dsb sy" ::: "memory");\n'
            '            {uint64_t copyEnd;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyEnd));native_legacy_copy_timing_observed(copyEnd-copyStart,length);}\n'
            '            shadowValid=false;OSSafeReleaseNULL(source);transferred=true;countFormat(9);\n'
            '            obsPath(5);\n'
            '            native_legacy_transfer_observed(kIOReturnSuccess,request,length);\n'
            '            finishTransfer(request,false,mach_absolute_time());\n'
            '            return;\n'
            '        }\n'
            '        if(!native_legacy_copy_layout(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),\n'
            '            bootMapping->getLength(),video.v_rowBytes,reinterpret_cast<const void *>(source->getVirtualAddress()),\n'
            '            source->getLength(),sourceStride,width,height)) {\n'
            '            OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnBadArgument,request,0);return;\n'
            '        }',
            '        if(half) {\n'
            '            if(!native_legacy_prepare_scanout()) {OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;}\n'
            '            uint64_t copyStart;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyStart));\n'
            '            if(video.v_width==width && video.v_height==height) {\n'
            '                if(!convertHalfRows(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),bootMapping->getLength(),video.v_rowBytes,\n'
            '                    reinterpret_cast<const void *>(source->getVirtualAddress()),source->getLength(),sourceStride,width,height)) {\n'
            '                    OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnBadArgument,request,0);return;\n'
            '                }\n'
            '            } else {\n'
            '                const uint8_t *table=halfTable();\n'
            '                const uint32_t dstW=(uint32_t)video.v_width,dstH=(uint32_t)video.v_height;\n'
            '                if(!table || sourceStride<(uint64_t)width*8 || sourceStride*(height-1)+(uint64_t)width*8>source->getLength()) {\n'
            '                    OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnBadArgument,request,0);return;\n'
            '                }\n'
            '                const uint8_t *srcBase=reinterpret_cast<const uint8_t *>(source->getVirtualAddress());\n'
            '                volatile uint8_t *dstBase=reinterpret_cast<volatile uint8_t *>(bootMapping->getVirtualAddress());\n'
            '                for(uint32_t y=0;y<dstH;++y) {\n'
            '                    const uint32_t sy=uint32_t((uint64_t)y*height/dstH);\n'
            '                    const uint64_t *in=reinterpret_cast<const uint64_t *>(srcBase+sourceStride*sy);\n'
            '                    volatile uint32_t *out=reinterpret_cast<volatile uint32_t *>(dstBase+video.v_rowBytes*y);\n'
            '                    for(uint32_t x=0;x<dstW;++x) {\n'
            '                        const uint64_t p=in[(uint64_t)x*width/dstW];\n'
            '                        const uint32_t r=uint32_t(p)&0xffff,g=uint32_t(p>>16)&0xffff,b=uint32_t(p>>32)&0xffff;\n'
            '                        const uint32_t rv=(r&0x8000)?0:table[r],gv=(g&0x8000)?0:table[g],bv=(b&0x8000)?0:table[b];\n'
            '                        out[x]=0xff000000u|(rv<<16)|(gv<<8)|bv;\n'
            '                    }\n'
            '                }\n'
            '            }\n'
            '            __asm__ volatile("dsb sy" ::: "memory");\n'
            '            {uint64_t copyEnd;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyEnd));native_legacy_copy_timing_observed(copyEnd-copyStart,length);}\n'
            '            shadowValid=false;OSSafeReleaseNULL(source);transferred=true;countFormat(9);\n'
            '            obsPath(5);\n'
            '            native_legacy_transfer_observed(kIOReturnSuccess,request,length);\n'
            '            finishTransfer(request,false,mach_absolute_time());\n'
            '            return;\n'
            '        }\n'
            '        if(video.v_width!=width || video.v_height!=height) {\n'
            '            if(!native_legacy_prepare_scanout()) {OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnNotReady,request,0);return;}\n'
            '            const uint32_t dstW=(uint32_t)video.v_width,dstH=(uint32_t)video.v_height;\n'
            '            uint64_t copyStart;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyStart));\n'
            '            const uint8_t *srcBase=reinterpret_cast<const uint8_t *>(source->getVirtualAddress());\n'
            '            volatile uint8_t *dstBase=reinterpret_cast<volatile uint8_t *>(bootMapping->getVirtualAddress());\n'
            '            for(uint32_t y=0;y<dstH;++y) {\n'
            '                const uint32_t sy=uint32_t((uint64_t)y*height/dstH);\n'
            '                const uint32_t *in=reinterpret_cast<const uint32_t *>(srcBase+sourceStride*sy);\n'
            '                volatile uint32_t *out=reinterpret_cast<volatile uint32_t *>(dstBase+video.v_rowBytes*y);\n'
            '                for(uint32_t x=0;x<dstW;++x)out[x]=in[(uint64_t)x*width/dstW];\n'
            '            }\n'
            '            __asm__ volatile("dsb sy" ::: "memory");\n'
            '            {uint64_t copyEnd;__asm__ volatile("isb\\n\\tmrs %0, cntpct_el0":"=r"(copyEnd));native_legacy_copy_timing_observed(copyEnd-copyStart,(uint64_t)dstW*dstH*4);}\n'
            '            shadowValid=false;OSSafeReleaseNULL(source);transferred=true;countFormat(8);obsPath(4);\n'
            '            native_legacy_transfer_observed(kIOReturnSuccess,request,length);\n'
            '            finishTransfer(request,false,mach_absolute_time());\n'
            '            return;\n'
            '        }\n'
            '        if(!native_legacy_copy_layout(reinterpret_cast<volatile void *>(bootMapping->getVirtualAddress()),\n'
            '            bootMapping->getLength(),video.v_rowBytes,reinterpret_cast<const void *>(source->getVirtualAddress()),\n'
            '            source->getLength(),sourceStride,width,height)) {\n'
            '            OSSafeReleaseNULL(source);native_legacy_transfer_observed(kIOReturnBadArgument,request,0);return;\n'
            '        }',
        ),
        (
            '            installBootDimensions((uint32_t)video.v_width,(uint32_t)video.v_height);\n'
            '            uint32_t width=0,height=0;getDisplayDimensions(&width,&height);\n'
            '            valid=width==video.v_width && height==video.v_height;\n'
            '            if(valid) {\n'
            '                OSSafeReleaseNULL(bootMapping);bootMapping=mapping;mapping=nullptr;primary=video.v_display==1;\n'
            '                valid=native_legacy_gop_mapping_observed(this,bootMapping,width,height);',
            '            // Logical canvas for Xiaomi 13 1080x2400 @3x panel: default 1125x2496 (375x832 pt, exact @3x multiples,\n'
            '            // 1.0417x isotropic hardware downscale on SM8550 DPU 9.0 VIG0 QSEED4). Override via fuxi-canvas=1080/1125/1170/1206.\n'
            '            uint32_t canvasW=(uint32_t)video.v_width,canvasH=(uint32_t)video.v_height;\n'
            '            if(video.v_width==1080u && video.v_height==2400u) {\n'
            '                unsigned canvasArg=1125u;PE_parse_boot_argn("fuxi-canvas",&canvasArg,sizeof(canvasArg));\n'
            '                if(canvasArg==1125u){canvasW=1125u;canvasH=2436u;}\n'
            '                else if(canvasArg==1170u){canvasW=1170u;canvasH=2598u;}\n'
            '                else if(canvasArg==1206u){canvasW=1206u;canvasH=2622u;}\n'
            '            }\n'
            '            installBootDimensions(canvasW,canvasH);\n'
            '            uint32_t width=0,height=0;getDisplayDimensions(&width,&height);\n'
            '            valid=width==canvasW && height==canvasH;\n'
            '            if(valid) {\n'
            '                OSSafeReleaseNULL(bootMapping);bootMapping=mapping;mapping=nullptr;primary=video.v_display==1;\n'
            '                IOLog("NativeLegacyDisplay: canvas=%ux%u physical=%ux%u\\n",width,height,(unsigned)video.v_width,(unsigned)video.v_height);\n'
            '                valid=native_legacy_gop_mapping_observed(this,bootMapping,(uint32_t)video.v_width,(uint32_t)video.v_height);',
        ),
    ]
    for old, new in replacements:
        require(source.count(old) == 1, f'Cannot locate NativeLegacyDisplay DPU anchor: {old[:80]!r}')
        source = source.replace(old, new, 1)
    return source


(OUT / 'OriginalLegacyFramebufferABI.h').write_text(header)
legacy_cpp = ROOT / 'drivers/GopFramebuffer/NativeLegacyDisplay.cpp'
legacy_original = legacy_cpp.read_text()
try:
    # Use the measured panel period for wake deadlines only. Keep the nominal
    # refresh properties, presentation reports and latch timestamps intact.
    display = adapt_fuxi_legacy_display(legacy_original)
    for old, new in (
        ('void armLatchTimer(bool initial) {', """uint64_t panelWakePeriod() const {
#if defined(NATIVE_LEGACY_FRAME_INFO)
        if (latchClock.period && latchClock.period > vsyncInterval - vsyncInterval/64 &&
            latchClock.period < vsyncInterval + vsyncInterval/64)
            return latchClock.period;
#endif
        return vsyncInterval;
    }
    void armLatchTimer(bool initial) {"""),
        # The 300 us lead frequently missed the panel edge, discarding the
        # anchor and forcing a full refresh of 150 us polling on the next frame.
        ('nanoseconds_to_absolutetime(300000ull,&latchLeadAbs);',
         'nanoseconds_to_absolutetime(1200000ull,&latchLeadAbs);'),
        ('nanoseconds_to_absolutetime(150000ull,&latchPollAbs);',
         'nanoseconds_to_absolutetime(300000ull,&latchPollAbs);'),
        ('const native_latch::Config cfg={gopVsyncPll,gopLatch2Stage,vsyncInterval,latchLeadAbs,latchPollAbs};',
         '''uint64_t lead=latchLeadAbs, poll=latchPollAbs;
        const uint32_t setting=__atomic_load_n(&fuxi_wake565,__ATOMIC_RELAXED);
        const uint32_t early=setting>>16, fine=setting&65535u;
        if(early>=300 && early<=2000 && fine>=100 && fine<=500) {
            nanoseconds_to_absolutetime(early*1000ull,&lead);
            nanoseconds_to_absolutetime(fine*1000ull,&poll);
        }
        const native_latch::Config cfg={gopVsyncPll,gopLatch2Stage,panelWakePeriod(),lead,poll};'''),
        ('volatile uint64_t native_legacy_latch_stats[3];', 'volatile uint64_t native_legacy_latch_stats[3]; volatile uint32_t fuxi_ticks563, fuxi_wake565, fuxi_sync572[4];'),
        ('void armVsync() {', 'void armVsync() { __atomic_fetch_add(&fuxi_sync572[0],1u,__ATOMIC_RELAXED); if(vsyncWanted()) __atomic_fetch_add(&fuxi_sync572[1],1u,__ATOMIC_RELAXED);'),
        ('            native_legacy_vsync_notify(this,now,', '            __atomic_fetch_add(&fuxi_sync572[2],1u,__ATOMIC_RELAXED); native_legacy_vsync_notify(this,now,'),
        ("noteEv('V');native_legacy_vsync_notify", "__atomic_fetch_add(&fuxi_sync572[3],1u,__ATOMIC_RELAXED);__atomic_fetch_add(&fuxi_ticks563,1u,__ATOMIC_RELAXED);noteEv('V');native_legacy_vsync_notify"),
    ):
        require(display.count(old) == 1, 'fuxi panel timing: ' + old)
        display = display.replace(old, new)
    legacy_cpp.write_text(display)
    print(run(['python3', ROOT / 'scripts/build-arm-driver.py', 'NativeLegacyDisplay'], text=True), end='')
finally:
    legacy_cpp.write_text(legacy_original)


def macho(data):
    """Load commands, segments and sections of an arm64e relocatable object."""
    magic, cpu, _, _, count = struct.unpack_from('<5I', data)
    require(magic == 0xfeedfacf and cpu == 0x100000c, 'arm64 Mach-O object')
    commands, segments, offset = [], [], 32
    for _ in range(count):
        command, size = struct.unpack_from('<2I', data, offset)
        commands.append((command, offset, size))
        if command == 0x19:
            nsects = struct.unpack_from('<I', data, offset + 64)[0]
            sections = []
            for i in range(nsects):
                at = offset + 72 + 80 * i
                va, length, fileoff = struct.unpack_from('<QQI', data, at + 32)
                sections.append({'name': data[at:at + 16].rstrip(b'\0').decode(), 'va': va, 'size': length,
                                 'fileoff': fileoff, 'command_offset': at})
            segments.append({'sections': sections})
        offset += size
    return {'commands': commands, 'segments': segments}


obj = OUT / 'NativeLegacyDisplay.o'
raw = obj.read_bytes()
image = macho(raw)
st = next(p for c, p, _ in image['commands'] if c == 2)
sy, count, strings, _ = struct.unpack_from('<4I', raw, st + 8)
symbols = []
for i in range(count):
    ix, kind, section, _, va = struct.unpack_from('<IBBHQ', raw, sy + i * 16)
    symbols.append((raw[strings + ix:raw.index(b'\0', strings + ix)].decode(), va, kind))
vtable = next(va for name, va, _ in symbols if name == '__ZTV19NativeLegacyDisplay')
entries = {}
for segment in image['segments']:
    for sec in segment['sections']:
        if sec['va'] <= vtable < sec['va'] + sec['size']:
            ro, rc = struct.unpack_from('<2I', raw, sec['command_offset'] + 56)
            for i in range(rc):
                offset, bits = struct.unpack_from('<2I', raw, ro + i * 8)
                if bits >> 27 & 1 and bits >> 25 & 3 == 3 and bits >> 28 == 11:
                    word = struct.unpack_from('<Q', raw, sec['fileoff'] + offset)[0]
                    entries[sec['va'] + offset] = (symbols[bits & 0xffffff][0], word)
compiled = [entries.get(vtable + 16 + i * 8) for i in range(len(slots))]
require(all(compiled) and vtable + 16 + len(slots) * 8 not in entries, f'Exact owned {len(slots)}-entry vtable')
for i, (name, word) in enumerate(compiled):
    require(word >> 63 and word >> 48 & 1 and word >> 49 & 3 == 0 and (word >> 32) & 0xffff == slots[i][1],
            f'Slot {i} ({name}) signed with IA, address diversity and the original diversity {slots[i][1]:#x}')
family = range(*(int(x, 16) for x in abi['family_text']))
bindings = {name: int(va, 16) + slide for name, va in abi['bindings'].items()}
owned, native = [], []
for i, (name, _) in enumerate(compiled):
    if name.startswith(('__ZN19NativeLegacyDisplay', '__ZNK19NativeLegacyDisplay')):
        owned.append(i)
    elif '25IOMobileFramebufferLegacy' in name:
        require(i not in pure, f'No unresolved original abstract target at slot {i}')
        require(bindings.get(name, slots[i][0] + slide) == slots[i][0] + slide, 'One original address per name')
        bindings[name] = slots[i][0] + slide
    else:
        require(i < BASE and slots[i][0] not in family, f'Slot {i} ({name}) is inherited unchanged by the original family')
        native.append(i)
require(pure <= set(owned), 'Every original abstract slot is implemented by the owned backend')
undefined = {n for n, _, k in symbols if k == 1 and 'IOMobileFramebufferLegacy' in n}
require(undefined <= set(bindings), 'Every original-class import is bound: ' + ', '.join(sorted(undefined - set(bindings))))

asm = OUT / 'original-bindings.S'
DATA = {'__ZN25IOMobileFramebufferLegacy10gMetaClassE', '__ZTV25IOMobileFramebufferLegacy'}
text, addresses = '.text\n.p2align 2\n', ''
for name, va in sorted(bindings.items()):
    target = f'{va:#x}'
    if name in DATA:
        addresses += f'.globl {name}\n.set {name}, {va:#x}\n'
    else:
        addresses += f'.globl {name}.original\n.set {name}.original, {target}\n'
        text += f'.globl {name}\n{name}:\n bti c\n b {name}.original\n'
asm.write_text(text)
(OUT / 'original-addresses.S').write_text(addresses)
sdk = run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', asm, '-o', OUT / 'original-bindings.o'])
run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', OUT / 'original-addresses.S', '-o', OUT / 'original-addresses.o'])
llvm = Path(run(['brew', '--prefix', 'llvm'], text=True).strip()) / 'bin'
late = OUT / 'NativeLegacyDisplay.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func', '--globalize-symbol=__GLOBAL__sub_I_NativeLegacyDisplay.cpp', obj, late])

r = json.loads((ROOT / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/iokit/DEVELOPMENT/IOPlatformExpert.cpo.json').read_text().strip().rstrip(','))


def compile_cpp(src, dst, extra=()):
    cmd, args, i = [], r['arguments'], 0
    while i < len(args):
        value = args[i]
        if value == r['file']:
            cmd.append(str(src))
        elif value == '-o':
            cmd += ['-o', str(dst)]
            i += 1
        elif value in ('-MF', '-MT', '-MJ'):
            i += 1
        elif value == '-Xclang' and args[i + 1].startswith('-W'):
            i += 1
        elif not value.startswith('-W'):
            cmd.append(value)
        i += 1
    cmd += ['-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter', '-Wno-unnecessary-virtual-specifier', '-Wno-c99-designator',
            '-Wno-reorder-init-list', '-Wno-deprecated-enum-enum-conversion', '-I', str(ROOT / '.cache/xnu-work/osfmk'), *extra]
    run(cmd, cwd=r['directory'])


source = DEVICE / 'package/LegacyDisplayProbe.cpp'
keystore_source = DEVICE / 'package/KeyStoreProbe.cpp'
gpu_probe_source = DEVICE / 'package/GpuPowerProbe.cpp'
thermal_probe_source = DEVICE / 'package/ThermalProbe.cpp'
cpufreq_probe_source = DEVICE / 'package/CpuFreqProbe.cpp'
compile_cpp(source, OUT / 'LegacyDisplayProbe.o', extra=['-I', str(ROOT / 'refer/QcomXnuUsbDebug/include')])

native_adreno = os.environ.get('XNU_NATIVE_ADRENO', '0') == '1'
adreno_stubs = '' if native_adreno else '''
// Strong stubs for optional GPU/trace weak imports referenced by NativeLegacyDisplay.cpp when
// CONFIG_XNU_NATIVE_ADRENO is disabled so the arm64e chained-fixup link emits zero unresolved weak imports.
extern "C" volatile uint32_t native_adreno_method_stats[20][4];
extern "C" bool native_adreno_fences(uint32_t *,uint32_t *) {return false;}
extern "C" bool native_adreno_fences_detail(uint32_t *,uint32_t *,uint32_t *) {return false;}
extern "C" bool native_adreno_surface_fence(uint64_t,uint64_t,uint64_t,void *) {return false;}
extern "C" void native_adreno_register_display_wake(void (*)(void *),void *) {}
extern "C" void native_adreno_arm_display_watch(uint32_t,uint32_t,uint32_t,bool) {}
extern "C" void native_adreno_disarm_display_watch(void) {}
extern "C" int native_gpu_trace_enabled(void) {return 0;}
extern "C" void native_gpu_trace_record(uint32_t,uint32_t,const uint64_t *,uint32_t) {}
'''

# Older Adreno740 has only the legacy fence API. Report unavailable so
# gpuWrote uses the existing fences_detail path, never a fabricated completion.
if native_adreno and not (ROOT / 'drivers/Adreno740/NativeAdrenoScanoutSync.h').exists():
    adreno_stubs += '''
extern "C" bool native_adreno_both_rings_fences(uint32_t *,uint32_t *,uint32_t *,uint32_t *) {return false;}
extern "C" bool native_adreno_ring_done_lockfree(uint32_t *,uint32_t *) {return false;}
extern "C" void native_adreno_scanout_released(void) {}
'''

support = OUT / 'LegacyDisplaySupport27.cpp'
support.write_text(f'''// SPDX-License-Identifier: BSD-2-Clause-Patent
// Generated by build-fuxi-legacy-display-27.py.
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
extern "C" IOMemoryDescriptor *native_legacy_surface_descriptor(OSObject *);
extern "C" OSObject *native_legacy_surface_create(OSObject *,void *,OSDictionary *);
extern "C" IOReturn native_legacy_surface_allocate(OSObject *);
extern "C" uint64_t native_legacy_surface_width(OSObject *),native_legacy_surface_height(OSObject *);
extern "C" uint64_t native_legacy_surface_stride(OSObject *);
extern "C" uint32_t native_legacy_surface_format(OSObject *),native_legacy_surface_planes(OSObject *);
extern "C" OSObject *native_legacy_default_surface_create(OSObject *root,uint32_t width,uint32_t height) {{
    if(!root || !width || !height || width>16384 || height>16384)return nullptr;
    const uint64_t stride=(uint64_t(width)*4+127)&~uint64_t(127);
    const uint64_t bytes=(stride*height+4095)&~uint64_t(4095);
    OSDictionary *properties=OSDictionary::withCapacity(6);
    if(!properties)return nullptr;
    const char *keys[]={{"IOSurfaceWidth","IOSurfaceHeight","IOSurfaceBytesPerRow",
                        "IOSurfaceBytesPerElement","IOSurfacePixelFormat","IOSurfaceAllocSize"}};
    const uint64_t values[]={{width,height,stride,4,0x42475241,bytes}};
    bool valid=true;
    for(unsigned i=0;i<6 && valid;++i) {{
        OSNumber *number=OSNumber::withNumber(values[i],64);
        valid=number && properties->setObject(keys[i],number);
        if(number)number->release();
    }}
    OSObject *surface=valid?native_legacy_surface_create(root,nullptr,properties):nullptr;
    properties->release();
    if(!surface){{printf("fuxi-fb: default surface factory failed\\n");return nullptr;}}
    IOReturn status=native_legacy_surface_allocate(surface);
    IOMemoryDescriptor *memory=native_legacy_surface_descriptor(surface);
    valid=status==kIOReturnSuccess && memory && memory->getLength()>=bytes &&
          native_legacy_surface_width(surface)==width && native_legacy_surface_height(surface)==height &&
          native_legacy_surface_stride(surface)==stride && native_legacy_surface_format(surface)==0x42475241 &&
          native_legacy_surface_planes(surface)==0;
    printf("fuxi-fb: default surface %p status 0x%x valid %u %ux%u stride %llu bytes %llu\\n",
           surface,status,valid,width,height,stride,bytes);
    if(!valid){{surface->release();return nullptr;}}
    return surface;
}}
extern "C" uint64_t native_legacy_surface_allocation(OSObject *surface) {{
    IOMemoryDescriptor *memory=native_legacy_surface_descriptor(surface);return memory?memory->getLength():0;
}}
extern "C" const unsigned native_legacy_request_layout[6]={{{R['rect0']},{R['rect1']},{R['masks']},{R['options']},{R['dims']},{R['surfaces']}}};
extern "C" {{
char boot_progress_ext[8][48];
char boot_progress_ext_wide[2][112];
volatile int32_t native_keyboard_hid_stats[6];
}}
static IOLock *fuxi_apps_smmu_lock;
extern "C" bool sm8550_apps_smmu_lock(void) {{
    IOLock *lock = __atomic_load_n(&fuxi_apps_smmu_lock, __ATOMIC_ACQUIRE);
    if (!lock) {{
        IOLock *candidate = IOLockAlloc();
        if (!candidate) return false;
        if (__atomic_compare_exchange_n(&fuxi_apps_smmu_lock, &lock, candidate, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            lock = candidate;
        else
            IOLockFree(candidate);
    }}
    IOLockLock(lock);
    return true;
}}
extern "C" void sm8550_apps_smmu_unlock(void) {{IOLockUnlock(fuxi_apps_smmu_lock);}}
extern "C" int boot_progress_prepare_scanout(void) {{return 1;}}
extern "C" void boot_progress_cancel_scanout(void) {{}}
extern "C" void boot_progress_stage(const char *) {{}}
extern "C" int boot_progress_pulse_anchor(uintptr_t,uint64_t,unsigned,unsigned,unsigned) {{return 0;}}
// Optional Adreno weak-import hooks not enabled on fuxi: supply strong definitions so the
// arm64e.kernel link resolves PAC auth pointers cleanly (equivalent to absent weak hooks).
extern "C" int boot_log_export_put(uint32_t,uint32_t,uint32_t,const void *,uint32_t) {{return -1;}}
extern "C" kern_return_t iokit_physical_descriptor_close_notify(IOMemoryDescriptor *,void (*)(void *),void *) {{return KERN_NOT_SUPPORTED;}}
// Optional sheng board hooks have no fuxi provider. Reject hardware-vblank
// registration so NativeLegacyDisplay retains its existing timer fallback.
extern "C" int sheng_dpu_vblank_register(void (*)(void *),void *) {{return -1;}}
extern "C" void sheng_dpu_vblank_arm(bool) {{}}
extern "C" uint64_t sheng_dpu_vblank_last_abs(void) {{return 0;}}
extern "C" void sheng_display_standby_notify(bool) {{}}
extern "C" void sheng_display_standby_wait_awake(void) {{}}
extern "C" void sheng_gpu_note_display_wait(void) {{}}
{adreno_stubs}''')
compile_cpp(support, OUT / 'LegacyDisplaySupport27.o')
compile_cpp(keystore_source, OUT / 'KeyStoreProbe.o')
compile_cpp(thermal_probe_source, OUT / 'ThermalProbe.o', extra=['-I', str(DEVICE / 'package')])
compile_cpp(cpufreq_probe_source, OUT / 'CpuFreqProbe.o', extra=['-I', str(DEVICE / 'package')])
compile_cpp(gpu_probe_source, OUT / 'GpuPowerProbe.o', extra=[
    '-I', str(DEVICE / 'package'),
    '-I', str(ROOT / 'drivers/Adreno740'),
    '-I', str(ROOT / 'kits/AdrenoPM4'),
    '-I', str(ROOT / 'kits/AdrenoFirmware'),
    '-I', str(ROOT / 'kits/ArmSmmu4K'),
    '-I', str(ROOT / 'kits/Sm8550Platform'),
    '-I', str(ROOT / 'build/sheng-gmu'),
    '-I', str(ROOT / 'build/sheng-gpu-smmu'),
    '-I', str(ROOT / 'build/adreno740/include'),
])

print(run(['python3', ROOT / 'scripts/build-arm-driver.py', 'NativeKeyStoreEvents'], text=True), end='')
keyevents = ROOT / 'build/apple-key-store-state'
keyevents_late = keyevents / 'NativeKeyStoreEvents.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func', '--globalize-symbol=__GLOBAL__sub_I_NativeKeyStoreEvents.cpp',
     keyevents / 'NativeKeyStoreEvents.o', keyevents_late])

print(run(['python3', ROOT / 'scripts/build-arm-driver.py', 'NativeGOPPresenter'], text=True), end='')
gop = ROOT / 'build/native-gop-presenter'
gop_late = gop / 'NativeGOPPresenter.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func', '--globalize-symbol=__GLOBAL__sub_I_NativeGOPPresenter.cpp',
     gop / 'NativeGOPPresenter.o', gop_late])

# round 80: SoftwareAES (NativeAES, an IOAESAccelerator of IOCryptoAcceleratorFamily) for FairPlay 0x899 & nonce 0x8a4
AES_OUT = OUT / 'software-aes'
AES_OUT.mkdir(parents=True, exist_ok=True)
aes_abi = json.loads((Path(__file__).resolve().parent / f'software-aes-{BUILD}.json').read_text())
require(aes_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'AES fixture of the same collection')
require(int(aes_abi['instance_size'], 16) == 0x120, 'IOAESAccelerator instance size of OriginalAESABI.h')
compile_cpp(ROOT / 'drivers/SoftwareAES/NativeAES.cpp', AES_OUT / 'NativeAES.o', extra=['-DNATIVE_AES_DARWIN26=1'])
aes_raw = (AES_OUT / 'NativeAES.o').read_bytes()
aes_img = macho(aes_raw)
aes_st = next(p for c, p, _ in aes_img['commands'] if c == 2)
aes_sy, aes_cnt, aes_strs, _ = struct.unpack_from('<4I', aes_raw, aes_st + 8)
aes_found = []
for i in range(aes_cnt):
    ix, kind, _, _, va = struct.unpack_from('<IBBHQ', aes_raw, aes_sy + i * 16)
    aes_found.append((aes_raw[aes_strs + ix:aes_raw.index(b'\0', aes_strs + ix)].decode(), va, kind))
aes_slots = [(int(t, 16), int(d, 16)) for t, d in aes_abi['slots']]
aes_pure = int(aes_abi['pure_target'], 16)
aes_bindings = {n: int(v, 16) + slide for n, v in aes_abi['bindings'].items()}
aes_vt = '__ZTV9NativeAES'
aes_vt_va = next(va for name, va, _ in aes_found if name == aes_vt)
aes_map = {}
for segment in aes_img['segments']:
    for sec in segment['sections']:
        if sec['va'] <= aes_vt_va < sec['va'] + sec['size']:
            ro, rc = struct.unpack_from('<2I', aes_raw, sec['command_offset'] + 56)
            for i in range(rc):
                off_, bits_ = struct.unpack_from('<2I', aes_raw, ro + i * 8)
                if bits_ >> 27 & 1 and bits_ >> 25 & 3 == 3 and bits_ >> 28 == 11:
                    w_ = struct.unpack_from('<Q', aes_raw, sec['fileoff'] + off_)[0]
                    aes_map[sec['va'] + off_] = (aes_found[bits_ & 0xffffff][0], w_)
aes_family = ('19IOCryptoAccelerator', '16IOAESAccelerator')
aes_entries = [aes_map.get(aes_vt_va + 16 + i * 8) for i in range(len(aes_slots) + 1)]
require(all(aes_entries[:len(aes_slots)]) and not aes_entries[len(aes_slots)], f'{aes_vt}: exactly the {len(aes_slots)} IOAESAccelerator entries')
aes_own = ('__ZN9NativeAES', '__ZNK9NativeAES')
for i, (name, word) in enumerate(aes_entries[:len(aes_slots)]):
    require(word >> 63 and word >> 48 & 1 and word >> 49 & 3 == 0 and (word >> 32) & 0xffff == aes_slots[i][1],
            f'{aes_vt} slot {i} ({name}) signed with the original diversity {aes_slots[i][1]:#x}')
    if name.startswith(aes_own):
        continue
    if any(c in name for c in aes_family):
        require(aes_slots[i][0] != aes_pure, f'{aes_vt} slot {i}: the abstract original slot is implemented')
        require(aes_bindings.setdefault(name, aes_slots[i][0] + slide) == aes_slots[i][0] + slide,
                f'{aes_vt} slot {i} ({name}) is the original entry')
aes_used = {n for n, _, k in aes_found if k == 1 and any(c in n for c in aes_family)}
require(not (aes_used - set(aes_bindings)), f'AES imports bound to the collection: {sorted(aes_used - set(aes_bindings))}')
aes_used |= {e[0] for e in aes_entries[:len(aes_slots)] if not e[0].startswith(aes_own) and any(c in e[0] for c in aes_family)}
aes_text, aes_addresses = '.text\n.p2align 2\n', ''
for name in sorted(aes_used):
    va = aes_bindings[name]
    if name.endswith('10gMetaClassE') or name.startswith('__ZTV'):
        aes_addresses += f'.globl {name}\n.set {name}, {va:#x}\n'
    else:
        aes_addresses += f'.globl {name}.original\n.set {name}.original, {va:#x}\n'
        aes_text += f'.globl {name}\n{name}:\n bti c\n b {name}.original\n'
(AES_OUT / 'aes-bindings.S').write_text(aes_text)
(AES_OUT / 'aes-addresses.S').write_text(aes_addresses)
for stem in ('aes-bindings', 'aes-addresses'):
    run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', AES_OUT / (stem + '.S'), '-o', AES_OUT / (stem + '.o')])
aes_late = AES_OUT / 'NativeAES.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func', '--globalize-symbol=__GLOBAL__sub_I_NativeAES.cpp',
     AES_OUT / 'NativeAES.o', aes_late])
compile_cpp(DEVICE / 'package/SoftwareAesProbe.cpp', AES_OUT / 'SoftwareAesProbe.o')
print(f'AES: {len(aes_used)} original bindings, {aes_vt} matches the original {len(aes_slots)} diversities')

# round 87: USB device/host mode (QcomDwc3: SM8550 DWC3 behind AppleUSBXDCI + AppleUSBXHCI)
def _pac_discriminator(name):
    mask = (1 << 64) - 1
    rotl = lambda x, b: ((x << b) | (x >> (64 - b))) & mask
    k0, k1 = struct.unpack('<2Q', bytes([0xb5, 0xd4, 0xc9, 0xeb, 0x79, 0x10, 0x4a, 0x79, 0x6f, 0xec, 0x8b, 0x1b, 0x42, 0x87, 0x81, 0xd4]))
    v = [0x736f6d6570736575 ^ k0, 0x646f72616e646f6d ^ k1, 0x6c7967656e657261 ^ k0, 0x7465646279746573 ^ k1]
    def rounds(n):
        for _ in range(n):
            v[0] = (v[0] + v[1]) & mask; v[1] = rotl(v[1], 13) ^ v[0]; v[0] = rotl(v[0], 32)
            v[2] = (v[2] + v[3]) & mask; v[3] = rotl(v[3], 16) ^ v[2]
            v[0] = (v[0] + v[3]) & mask; v[3] = rotl(v[3], 21) ^ v[0]
            v[2] = (v[2] + v[1]) & mask; v[1] = rotl(v[1], 17) ^ v[2]; v[2] = rotl(v[2], 32)
    data = name.encode()
    full = len(data) & ~7
    for i in range(0, full, 8):
        m = struct.unpack_from('<Q', data, i)[0]
        v[3] ^= m; rounds(2); v[0] ^= m
    b = (len(data) << 56) & mask
    for i, c in enumerate(data[full:]):
        b |= c << (8 * i)
    v[3] ^= b; rounds(2); v[0] ^= b; v[2] ^= 0xff; rounds(4)
    return (v[0] ^ v[1] ^ v[2] ^ v[3]) % 0xffff + 1

def _obj_symbols_and_vtable(raw_bytes, vt_name, count):
    img_ = macho(raw_bytes)
    st_ = next(p for c, p, _ in img_['commands'] if c == 2)
    sy_, cnt_, strs_, _ = struct.unpack_from('<4I', raw_bytes, st_ + 8)
    found_ = []
    for i in range(cnt_):
        ix, kind, _, _, va = struct.unpack_from('<IBBHQ', raw_bytes, sy_ + i * 16)
        found_.append((raw_bytes[strs_ + ix:raw_bytes.index(b'\0', strs_ + ix)].decode(), va, kind))
    vt_va = next(va for name, va, _ in found_ if name == vt_name)
    rmap = {}
    for segment in img_['segments']:
        for sec in segment['sections']:
            if sec['va'] <= vt_va < sec['va'] + sec['size']:
                ro, rc = struct.unpack_from('<2I', raw_bytes, sec['command_offset'] + 56)
                for i in range(rc):
                    off_, bits_ = struct.unpack_from('<2I', raw_bytes, ro + i * 8)
                    if bits_ >> 27 & 1 and bits_ >> 25 & 3 == 3 and bits_ >> 28 == 11:
                        w_ = struct.unpack_from('<Q', raw_bytes, sec['fileoff'] + off_)[0]
                        rmap[sec['va'] + off_] = (found_[bits_ & 0xffffff][0], w_)
    return found_, [rmap.get(vt_va + 16 + i * 8) for i in range(count)]

USB = DEVICE / 'drivers/QcomDwc3'
require((USB / 'QcomDwc3.cpp').exists(), 'QcomDwc3 module directory')
USB_OUT = OUT / 'qcom-dwc3'
USB_OUT.mkdir(parents=True, exist_ok=True)
usb_abi = json.loads((Path(__file__).resolve().parent / f'usb-xdci-{BUILD}.json').read_text())
require(usb_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'USB XDCI fixture of the same collection')
usb_slots = [(int(t, 16), int(d, 16)) for t, d in usb_abi['slots']]
usb_methods = {int(k): v for k, v in usb_abi['methods'].items()}
usb_pure = {i for i, (t, _) in enumerate(usb_slots) if t == aes_pure}
usb_names = {179: 'XDCI_KEEP_CONFIGURATIONS', 227: 'XDCI_DESIRED_POWER', 267: 'XDCI_TRANSPORT_ACTIVE', 268: 'XDCI_POWER_ON',
             269: 'XDCI_POWER_OFF', 270: 'XDCI_PARAMETERS', 275: 'XDCI_CONTROLLER_RESET', 277: 'XDCI_PERIODIC_USAGE',
             278: 'XDCI_PERIODIC_SET'}
usb_header = '// Generated from the reviewed AppleUSBXDCI fixture; opaque private storage only.\n#pragma once\n#include <IOKit/IOService.h>\n'
for slot, macro in usb_names.items():
    usb_header += f'#define {macro} {usb_methods[slot]["name"]}\n'
usb_header += f'''class AppleUSBXDCI : public IOService {{
 OSDeclareAbstractStructors(AppleUSBXDCI)
 unsigned char originalPrivate[{usb_abi['instance_size']}-sizeof(IOService)];
public:
 void free() override;
 bool init(OSDictionary *properties=nullptr) override;
 IOReturn setProperties(OSObject *) override;
 bool start(IOService *) override;
 void stop(IOService *) override;
 bool terminate(IOOptionBits options=0) override;
 IOWorkLoop *getWorkLoop() const override;
 IOReturn callPlatformFunction(const OSSymbol *,bool,void *,void *,void *,void *) override;
 IOReturn setPowerState(unsigned long,IOService *) override;
 unsigned long maxCapabilityForDomainState(IOPMPowerFlags) override;
 unsigned long initialPowerStateForDomainState(IOPMPowerFlags) override;
 IOReturn powerStateWillChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
 IOReturn powerStateDidChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
'''
for i in range(usb_abi.get('base_slots', 168), len(usb_slots)):
    m = usb_methods[i]
    suffix = '=0' if i in usb_pure else ''
    usb_header += f' virtual {m["returns"]} {m["name"]}({m["parameters"]}){suffix};\n'
usb_header += f'}};\nstatic_assert(sizeof(AppleUSBXDCI)=={usb_abi["instance_size"]},"Original controller instance size");\n'
(USB_OUT / 'OriginalUsbXdciABI.h').write_text(usb_header)

xhci_abi = json.loads((Path(__file__).resolve().parent / f'usb-xhci-{BUILD}.json').read_text())
require(xhci_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'USB XHCI fixture of the same collection')
xhci_slots = [(int(t, 16), int(d, 16)) for t, d in xhci_abi['slots']]
xhci_methods = {int(k): v for k, v in xhci_abi['methods'].items()}
xhci_names = {188: 'XHCI_DESIRED_POWER', 315: 'XHCI_READ64', 317: 'XHCI_WRITE64'}
xhci_header = '// Generated from the reviewed AppleUSBXHCI fixture; opaque private storage only.\n#pragma once\n#include <IOKit/IOService.h>\n'
for slot, macro in xhci_names.items():
    xhci_header += f'#define {macro} {xhci_methods[slot]["name"]}\n'
xhci_header += f'''class AppleUSBXHCI : public IOService {{
 OSDeclareAbstractStructors(AppleUSBXHCI)
 unsigned char originalPrivate[{xhci_abi['instance_size']}-sizeof(IOService)];
public:
 void free() override;
 bool init(OSDictionary *properties=nullptr) override;
 IOReturn setProperties(OSObject *) override;
 bool didTerminate(IOService *,IOOptionBits,bool *) override;
 void systemWillShutdown(IOOptionBits) override;
 void registerService(IOOptionBits options=0) override;
 bool start(IOService *) override;
 void stop(IOService *) override;
 bool open(IOService *,IOOptionBits options=0,void *arg=nullptr) override;
 void close(IOService *,IOOptionBits options=0) override;
 bool handleOpen(IOService *,IOOptionBits,void *) override;
 void handleClose(IOService *,IOOptionBits) override;
 bool handleIsOpen(const IOService *) const override;
 bool terminate(IOOptionBits options=0) override;
 bool matchPropertyTable(OSDictionary *,SInt32 *) override;
 bool attach(IOService *) override;
 IOWorkLoop *getWorkLoop() const override;
 IOReturn message(UInt32,IOService *,void *arg=nullptr) override;
 void PMstop() override;
 IOReturn setPowerState(unsigned long,IOService *) override;
 unsigned long maxCapabilityForDomainState(IOPMPowerFlags) override;
 unsigned long initialPowerStateForDomainState(IOPMPowerFlags) override;
 IOReturn powerStateWillChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
 IOReturn powerStateDidChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
'''
for i in range(xhci_abi.get('base_slots', 168), len(xhci_slots)):
    m = xhci_methods[i]
    xhci_header += f' virtual {m["returns"]} {m["name"]}({m["parameters"]});\n'
xhci_header += f'}};\nstatic_assert(sizeof(AppleUSBXHCI)=={xhci_abi["instance_size"]},"Original controller instance size");\n'
(USB_OUT / 'OriginalUsbXhciABI.h').write_text(xhci_header)

usb_flags = ['-I', str(USB_OUT), '-I', str(USB), '-I', str(DEVICE / 'package')]
compile_cpp(USB / 'QcomDwc3.cpp', USB_OUT / 'QcomDwc3.o', extra=usb_flags)
compile_cpp(DEVICE / 'package/UsbProbe.cpp', USB_OUT / 'UsbProbe.o', extra=usb_flags)
usb_raw = (USB_OUT / 'QcomDwc3.o').read_bytes()
usb_vt = '__ZTV12QcomDwc3Xdci'
usb_found, usb_entries = _obj_symbols_and_vtable(usb_raw, usb_vt, len(usb_slots))
usb_bindings = {n: int(v, 16) + slide for n, v in usb_abi['bindings'].items()}
require(all(usb_entries), f'{usb_vt}: at least the {len(usb_slots)} AppleUSBXDCI entries')
for i, (name, word) in enumerate(usb_entries):
    require(word >> 63 and word >> 48 & 1 and word >> 49 & 3 == 0 and (word >> 32) & 0xffff == usb_slots[i][1],
            f'{usb_vt} slot {i} ({name}) signed with the original diversity {usb_slots[i][1]:#x}')
    if '12AppleUSBXDCI' in name:
        require(i not in usb_pure, f'{usb_vt} slot {i} ({name}) implements an abstract original slot')
        require(usb_bindings.setdefault(name, usb_slots[i][0] + slide) == usb_slots[i][0] + slide, f'{name}: one original address')
    elif not name.startswith(('__ZN12QcomDwc3Xdci', '__ZNK12QcomDwc3Xdci')):
        require(i < usb_abi.get('base_slots', 168), f'{usb_vt} slot {i} ({name}) is inherited from IOService')
usb_slot_by_diversity = {d: i for i, (_, d) in enumerate(usb_slots)}
for name in sorted({n for n, _, k in usb_found if k == 1 and '12AppleUSBXDCI' in n} - set(usb_bindings)):
    slot = usb_slot_by_diversity.get(_pac_discriminator(name[1:]))
    require(slot is not None and slot not in usb_pure, f'{name}: an original concrete AppleUSBXDCI slot')
    usb_bindings[name] = usb_slots[slot][0] + slide

USB_DATA = {'__ZN12AppleUSBXDCI10gMetaClassE', '__ZTV12AppleUSBXDCI'}
usb_text, usb_addresses = '.text\n.p2align 2\n', ''
for name, va in sorted(usb_bindings.items()):
    if name in USB_DATA:
        usb_addresses += f'.globl {name}\n.set {name}, {va:#x}\n'
    else:
        usb_addresses += f'.globl {name}.original\n.set {name}.original, {va:#x}\n'
        usb_text += f'.globl {name}\n{name}:\n bti c\n b {name}.original\n'
(USB_OUT / 'usb-bindings.S').write_text(usb_text)
(USB_OUT / 'usb-addresses.S').write_text(usb_addresses)
for stem in ('usb-bindings', 'usb-addresses'):
    run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', USB_OUT / (stem + '.S'), '-o', USB_OUT / (stem + '.o')])
usb_late = USB_OUT / 'QcomDwc3.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func', '--globalize-symbol=__GLOBAL__sub_I_QcomDwc3.cpp',
     USB_OUT / 'QcomDwc3.o', usb_late])
print(f'USB: {len(usb_bindings)} original bindings, {usb_vt} matches the original {len(usb_slots)} diversities')

archive = OUT / 'libNativeLegacyDisplay.late.a'
archive.unlink(missing_ok=True)
run(['xcrun', 'ar', 'rcs', archive, late, OUT / 'original-bindings.o', OUT / 'original-addresses.o',
     OUT / 'LegacyDisplayProbe.o', OUT / 'LegacyDisplaySupport27.o', OUT / 'ThermalProbe.o', OUT / 'CpuFreqProbe.o',
     OUT / 'GpuPowerProbe.o', gop_late, OUT / 'KeyStoreProbe.o', keyevents_late,
     aes_late, AES_OUT / 'aes-bindings.o', AES_OUT / 'aes-addresses.o', AES_OUT / 'SoftwareAesProbe.o',
     usb_late, USB_OUT / 'usb-bindings.o', USB_OUT / 'usb-addresses.o', USB_OUT / 'UsbProbe.o'])

sources = [
    ROOT / 'drivers/GopFramebuffer/NativeLegacyDisplay.cpp',
    ROOT / 'drivers/GopFramebuffer/NativeLegacyRequest.h',
    ROOT / 'drivers/GopFramebuffer/NativeLatchSchedule.h',
    ROOT / 'drivers/GopFramebuffer/NativeScanReturn.h',
    ROOT / 'drivers/GopFramebuffer/NativeSnapshotPin.h',
    ROOT / 'drivers/GopFramebuffer/NativeTimedPresent.h',
    ROOT / 'drivers/GopFramebuffer/NativeGOPPresenter.cpp',
    ROOT / 'drivers/GopFramebuffer/NativeGOPWire.h',
    ROOT / 'drivers/GopFramebuffer/NativeHalfCodes.h',
    ROOT / 'drivers/GopFramebuffer/NativeGpuTrace.h',
    ROOT / 'drivers/AppleKeyStoreState/NativeKeyStoreEvents.cpp',
    source,
    keystore_source,
    thermal_probe_source,
    cpufreq_probe_source,
    gpu_probe_source,
    DEVICE / 'package/GpuPowerBoard.h',
    DEVICE / 'package/BootLatencyTrace.h',
    ABI_PATH,
    Path(__file__).resolve(),
]


def source_name(path):
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


(OUT / 'build-report.json').write_text(json.dumps(dict(
    source_sha256={source_name(p): sha(p) for p in sources},
    generated_abi_sha256=sha(OUT / 'OriginalLegacyFramebufferABI.h'),
    kernelcache_sha256=abi['kernelcache_sha256'],
    compiled_object_sha256=sha(obj),
    archive_sha256=sha(archive),
    bindings={n: hex(v) for n, v in bindings.items()},
    virtual_entries=len(slots),
    owned_entries=owned,
    inherited_native_entries=native,
    original_bindings='fixed-collection-addresses',
    original_instructions_modified=False,
), indent=2) + '\n')
print(f'Built fuxi Legacy display + KeyStore archive on V57AP {BUILD}: {len(owned)} owned, {len(native)} native, {len(bindings)} original bindings')
