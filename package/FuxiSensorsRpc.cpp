// SPDX-License-Identifier: BSD-2-Clause-Patent
// fuxi round 343: the ADSP sensors PD's FastRPC reverse file service, stage 1 of the sensors (proximity, light, accel, gyro, mag).
//
// The portable service is SensorsRpc.c / SensorsPack.c (UniXNU contributors, BSD-2-Clause-Patent; taken from scyx2611/fuxi-ios
// xnu/fuxi-sensors, which runs it on this phone). This is its glue for our kernel, after that repo's fuxi_sensors_rpc.c:
//   - the GLINK channel "fastrpcglink-apps-dsp" is AudioProbe's (one channel per name): we send on it and get its messages through
//     fuxi_fastrpc_set_rx, keeping only the sensors PD's answers (ctx low byte 2);
//   - the 8 MiB arena at 0xd0800000 (free low DRAM, outside XNU; 0xe8000000 is in use), write-combined, zeroed by hand;
//   - the sensors PD's streams (compute-cb11: 0x1004/0x1084, 0x1064) in pass-through with our SMMU planner, context bank 4.
//     The old FuxiSensorProbe put 0x1005/0x1085/0x1065 (the audio PD's) in pass-through, the likely reason it hung;
//   - the registry and config files come from the pack /private/var/ngpu/sensors/pack.bin (scripts/make-sensor-pack.py).
// Stage 1's question: does the sensor PD come up and announce its SSC client service (QRTR 0x190)? Logged once.
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOLocks.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <sys/types.h>
#include <sys/fcntl.h>
#include <sys/vnode.h>
#include <sys/uio.h>
#include <sys/kauth.h>
#include <sys/proc.h>
#include "AppsSmmuLock.h"

extern "C" int vn_rdwr(enum uio_rw rw, struct vnode *vp, caddr_t base, int len, off_t offset, enum uio_seg segflg, int ioflg,
    kauth_cred_t cred, int *aresid, proc_t p);
extern "C" {
#include "ShengAdsp.h"
#include "QcomQrtr.h"
#include "SmmuBypass.h"
#include "SensorsRpc.h"
QcomQrtr *sheng_qrtr_get(void);
ShengAdspChannel *fuxi_fastrpc_channel(void);
void fuxi_fastrpc_set_rx(void (*fn)(void *, const uint8_t *, uint32_t));
int fuxi_sensors_rpc_start(uint32_t log_level);
int fuxi_sensors_rpc_status(SsrStatus *out);
void fuxi_sensors_rpc_log_smmu(const char *tag);
}

namespace {
constexpr uint64_t kArenaPa = 0xd0800000ULL;   // r346: 0xe8000000 is the bootloader's (r343 reset); low DRAM next to audio's 0xd0000000
constexpr uint32_t kBank = 4;
constexpr uint64_t kSmmuPhys = 0x15000000ULL, kSmmuSize = 0x00100000ULL;
constexpr uint16_t kStreams[] = {0x1004u, 0x1084u, 0x1064u};
constexpr uint32_t kSnsClientSvc = 0x190;
const char kPack[] = "/private/var/ngpu/sensors/pack.bin";

SsrCore *gCore;
IOMemoryMap *gArena;
IOLock *gLock;
volatile uint32_t gPending;

uint64_t nowMs(void *) {uint64_t ns = 0; absolutetime_to_nanoseconds(mach_absolute_time(), &ns); return ns / 1000000ull;}
void wake() {
    IOLockLock(gLock);
    gPending = 1;
    IOLockWakeup(gLock, (event_t)&gPending, false);
    IOLockUnlock(gLock);
}
void receive(void *, const uint8_t *data, uint32_t length) {
    if (length < 12 || data[0] != 2) return;   // another PD's answer (audio's ctx is 0x3a3)
    ssr_core_receive(gCore, data, length);
    wake();
}
int send(void *, const uint8_t *m, uint32_t n) {return sheng_adsp_send(fuxi_fastrpc_channel(), m, n) ? -1 : 0;}
void waitFor(void *, uint32_t ms) {
    IOLockLock(gLock);
    if (!gPending) {
        uint64_t deadline;
        clock_interval_to_deadline(ms ? ms : 1, kMillisecondScale, &deadline);
        IOLockSleepDeadline(gLock, (event_t)&gPending, deadline, THREAD_UNINT);
    }
    gPending = 0;
    IOLockUnlock(gLock);
}
void trace(void *, const char *line) {if (line) {IOLog("[sensors] %s\n", line);}}
void publish(void *) {__asm__ volatile("dsb sy" ::: "memory");}

uint32_t smmuRd(void *ctx, unsigned o) {return *reinterpret_cast<volatile uint32_t *>(reinterpret_cast<uintptr_t>(ctx) + o);}
void smmuWr(void *ctx, unsigned o, uint32_t v) {
    *reinterpret_cast<volatile uint32_t *>(reinterpret_cast<uintptr_t>(ctx) + o) = v;
    __asm__ volatile("dsb sy" ::: "memory");
}
int prepare(void *) {
    IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(kSmmuPhys, kSmmuSize, kIODirectionInOut);
    IOMemoryMap *map = md ? md->map(kIOMapInhibitCache) : nullptr;
    OSSafeReleaseNULL(md);
    if (!map) return -12;
    uint32_t mask = 0;
    const char *why = "";
    {
        AppsSmmuLock lock;
        struct smmu_io io = {reinterpret_cast<void *>(map->getVirtualAddress()), smmuRd, smmuWr};
        for (unsigned i = 0; i < sizeof kStreams / sizeof *kStreams; ++i) {
            struct smmu_plan plan = smmu_plan_bypass(&io, kStreams[i], kArenaPa, SSR_ARENA_BYTES);
            const char *e = plan.error ? plan.error : smmu_configure_bypass(&io, &plan, kStreams[i]);
            if (!e) mask |= 1u << i; else why = e;
        }
    }
    map->release();
    IOLog("[sensors] smmu pass-through mask %#x %s\n", mask, why);
    return (mask & 1u) ? 0 : -5;
}

int packSize(void *, uint64_t *size) {
    vfs_context_t ctx = vfs_context_create(nullptr);
    if (!ctx) return SsrPackError;
    vnode_t vp = nullptr;
    int err = vnode_open(kPack, FREAD | O_NOFOLLOW, 0, 0, &vp, ctx);
    int rc = err == ENOENT ? SsrPackNotYet : err ? SsrPackError : SsrPackOk;
    if (!err) {
        struct vnode_attr va;
        VATTR_INIT(&va);
        VATTR_WANTED(&va, va_data_size);
        if (vnode_getattr(vp, &va, ctx) || !VATTR_IS_SUPPORTED(&va, va_data_size)) rc = SsrPackError;
        else *size = va.va_data_size;
        vnode_close(vp, FREAD, ctx);
    }
    vfs_context_rele(ctx);
    return rc;
}
int packRead(void *, uint64_t offset, void *to, uint32_t length) {
    if (!length) return 0;
    vfs_context_t ctx = vfs_context_create(nullptr);
    if (!ctx) return -1;
    vnode_t vp = nullptr;
    int err = vnode_open(kPack, FREAD | O_NOFOLLOW, 0, 0, &vp, ctx);
    int resid = 0;
    if (!err) {
        err = vn_rdwr(UIO_READ, vp, (caddr_t)to, (int)length, (off_t)offset, UIO_SYSSPACE, IO_NOAUTH, vfs_context_ucred(ctx), &resid,
                      vfs_context_proc(ctx));
        vnode_close(vp, FREAD, ctx);
    }
    vfs_context_rele(ctx);
    return (!err && !resid) ? 0 : -1;
}
void *alloc(void *, uint32_t bytes) {
    void *p = bytes ? IOMallocZero(bytes) : nullptr;
    return p;
}

void rpcThread(void *, wait_result_t) {
    // The channel is AudioProbe's; it is up once the audio PD has started.
    ShengAdspChannel *ch = nullptr;
    for (int i = 0; i < 1800 && !(ch = fuxi_fastrpc_channel()); ++i) IOSleep(100);
    if (!ch) {IOLog("[sensors] no fastrpc channel\n"); thread_terminate(current_thread()); return;}
    fuxi_fastrpc_set_rx(receive);
    ssr_core_channel(gCore, 1);
    wake();
    bool announced = false;
    uint64_t lastCheck = 0;
    while (ssr_core_step(gCore)) {
        const uint64_t now = nowMs(nullptr);
        if (!announced && now - lastCheck > 2000) {
            lastCheck = now;
            QcomQrtr *q = sheng_qrtr_get();
            if (q && qcom_qrtr_find_remote(q, kSnsClientSvc) >= 0) {
                announced = true;
                IOLog("[sensors] SNS client service 0x190 is up (stage %d calls %u opens %u missing %u)\n", (int)gCore->status.stage,
                      gCore->status.calls, gCore->status.opens, gCore->status.missing);
            }
        }
    }
    IOLog("[sensors] rpc stopped stage %d err %d calls %u opens %u missing %u note %s\n", (int)gCore->status.stage, (int)gCore->status.error,
          gCore->status.calls, gCore->status.opens, gCore->status.missing, gCore->status.note);
    thread_terminate(current_thread());
}
}   // namespace

extern "C" int fuxi_sensors_rpc_status(SsrStatus *out) {
    if (!out || !gCore) return -19;
    *out = gCore->status;
    return 0;
}
extern "C" void fuxi_sensors_rpc_log_smmu(const char *) {}

// fuxi r351: called by fuxi_sensors.c (the reference SSC manager) with its log level
extern "C" int fuxi_sensors_rpc_start(uint32_t log_level) {
    if (gCore) return 0;
    IODeviceMemory *d = IODeviceMemory::withRange(kArenaPa, SSR_ARENA_BYTES);
    gArena = d ? d->map(kIOMapAnywhere | kIOMapWriteCombineCache) : nullptr;
    OSSafeReleaseNULL(d);
    gLock = IOLockAlloc();
    gCore = static_cast<SsrCore *>(IOMallocZero(sizeof(SsrCore)));
    uint8_t *bounce = static_cast<uint8_t *>(IOMallocZero(SSR_BOUNCE));
    if (!gArena || !gLock || !gCore || !bounce) {IOLog("[sensors] setup failed\n"); return -12;}
    volatile uint8_t *a = reinterpret_cast<volatile uint8_t *>(gArena->getVirtualAddress());
    for (uint32_t i = 0; i < SSR_ARENA_BYTES; ++i) a[i] = 0;   // write-combined: no bzero (DC ZVA)
    __asm__ volatile("dsb sy" ::: "memory");
    static const SsrOps kOps = {nullptr, nowMs, send, waitFor, trace, publish, prepare, packSize, packRead, alloc};
    const SsrConfig cfg = {reinterpret_cast<uint8_t *>(gArena->getVirtualAddress()), kArenaPa, SSR_ARENA_BYTES, bounce, 4242, kBank, log_level};
    ssr_core_init(gCore, &kOps, &cfg);
    thread_t th = nullptr;
    if (kernel_thread_start(rpcThread, nullptr, &th) == KERN_SUCCESS) thread_deallocate(th);
    {   // r377: the arena maps as Device-GRE (PAR_EL1.ATTR 0x0c), not Normal: no unaligned access, no DC ZVA (see put32/clear in SensorsRpc.c)
        uint64_t par = 0, mair = 0;
        __asm__ volatile("at s1e1r, %1\n\tisb\n\tmrs %0, par_el1" : "=r"(par) : "r"(gArena->getVirtualAddress()));
        __asm__ volatile("mrs %0, mair_el1" : "=r"(mair));
        IOLog("[sensors] arena par %#llx attr %#llx mair %#llx\n", par, par >> 56, mair);
    }
    IOLog("[sensors] rpc service started (arena %#llx bank %u)\n", kArenaPa, kBank);
    return 0;
}
