// SPDX-License-Identifier: BSD-2-Clause-Patent
// Staged bring-up and runtime driver for the Xiaomi 13 (fuxi, SM8550) ST FingerTip FTM5 SPI touch controller.
// `fuxi-touch=<n>`:
//   1  read-only snapshot: GCC branches, S4 DFS levels, touch pins, RPMh cmd-db touch rails
//   2  vote ldob12/ldom6 through RPMh, enable QUP1 SE4 clocks, configure pins, read GENI SPI identity
//   3  GENI SPI init + 12 MHz clock + SMMU bypass DMA if FIFO disabled, reset FTM5, verify chip id (36 40)
//   4  start sensing, arm TLMM GPIO 25 falling-edge IRQ (GIC SPI 32+208), drain FIFO, publish contacts to NativeHidInput
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <string.h>
#include <libkern/libkern.h>
#include <libkern/c++/OSSharedPtr.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>
extern "C" {
#include "GeniSpi.h"
#include "FtsProtocol.h"
#include "FtsTouchCore.h"
#include "TouchBoard.h"
#include "FuxiTouchBoard.h"
#include "QcomRpmh.h"
#include "SmmuBypass.h"
}
#include "AppsSmmuLock.h"

// NativeHidInput reads 12 slots and normalizes x from 0..30480 and y from 0..20320 to 0..32767.
constexpr unsigned kPublishSlots = 12;
constexpr int kHidXMax = 30480, kHidYMax = 20320;

extern "C" {
char native_touch_rows[4][120];
volatile uint32_t native_touch_loop_step;
volatile uint32_t native_touch_stage_req, native_touch_stage_done, native_touch_step, native_touch_frames,
    native_touch_valid, native_touch_contacts, native_touch_hid_reports;
volatile int native_touch_error;
volatile int native_touch_last_x = -1, native_touch_last_y = -1;
// Latest finger set for the HID digitizer source; sequence is odd while written.
volatile uint32_t native_touch_seq;
volatile uint32_t native_touch_count;
volatile int native_touch_xs[kPublishSlots], native_touch_ys[kPublishSlots], native_touch_ids[kPublishSlots];
// [0] 0 not armed, 1 armed, 2 attach failed, [1] interrupts, [2] spurious, [3] attach status
volatile uint32_t native_touch_irq_stats[4];
extern volatile uint32_t native_touch_hid_multi[3];
extern volatile uint32_t native_touch_edge_install[3];
extern volatile uint32_t native_touch_edge_stats[4];
extern IOReturn armcpu_spi_attach(uint32_t intid, bool edge, void (*handler)(void *), void *context,
                                  uint32_t *readback, uint64_t *router);
}

namespace {
struct Region {OSSharedPtr<IOMemoryMap> keep; uintptr_t va = 0;};

bool mapRegion(uint64_t phys, uint64_t length, Region &region) {
    IODeviceMemory *memory = IODeviceMemory::withRange(phys, length);
    if (!memory) return false;
    region.keep = OSSharedPtr<IOMemoryMap>(memory->map(kIOMapAnywhere | kIOMapInhibitCache), OSNoRetain);
    memory->release();
    region.va = region.keep ? static_cast<uintptr_t>(region.keep->getVirtualAddress()) : 0;
    return region.va != 0;
}
uint32_t rd32(uintptr_t base, uint32_t reg) {return *reinterpret_cast<volatile uint32_t *>(base + reg);}
void wr32(uintptr_t base, uint32_t reg, uint32_t value) {
    *reinterpret_cast<volatile uint32_t *>(base + reg) = value;
    __asm__ volatile("dsb sy" ::: "memory");
}

constexpr size_t kDmaBytes = 64 * 1024;
void cacheRange(void *p, size_t len, int op) {   // 0 clean, 1 clean+invalidate, 2 invalidate
    uint64_t ctr;
    __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    size_t line = 4u << ((ctr >> 16) & 15);
    uintptr_t a = reinterpret_cast<uintptr_t>(p) & ~(line - 1), end = reinterpret_cast<uintptr_t>(p) + len;
    for (; a < end; a += line) {
        if (op == 0) __asm__ volatile("dc cvac, %0" :: "r"(a) : "memory");
        else if (op == 1) __asm__ volatile("dc civac, %0" :: "r"(a) : "memory");
        else __asm__ volatile("dc ivac, %0" :: "r"(a) : "memory");
    }
    __asm__ volatile("dsb sy" ::: "memory");
}
void dmaClean(void *, void *p, size_t len) {cacheRange(p, len, 0);}
void dmaCleanInval(void *, void *p, size_t len) {cacheRange(p, len, 1);}
void dmaInval(void *, void *p, size_t len) {cacheRange(p, len, 2);}
uint32_t smmuRd(void *ctx, unsigned o) {return rd32(reinterpret_cast<uintptr_t>(ctx), o);}
void smmuWr(void *ctx, unsigned o, uint32_t v) {wr32(reinterpret_cast<uintptr_t>(ctx), o, v);}

uint32_t ioRd(void *ctx, uint32_t reg) {return rd32(reinterpret_cast<uintptr_t>(ctx), reg);}
void ioWr(void *ctx, uint32_t reg, uint32_t value) {wr32(reinterpret_cast<uintptr_t>(ctx), reg, value);}
void ioDelayUs(void *, unsigned us) {
    if (us > 50) {IODelay(us); return;}
    uint64_t frequency = 0, start = 0, now = 0;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(frequency));
    __asm__ volatile("isb\n\tmrs %0, cntpct_el0" : "=r"(start));
    const uint64_t ticks = (frequency ? frequency : 19200000) * us / 1000000 + 1;
    do {__asm__ volatile("isb\n\tmrs %0, cntpct_el0" : "=r"(now));} while (now - start < ticks);
}

constexpr uint32_t kPullDown = 1, kPullUp = 3, kOutputEnable = 1u << 9, kOutHigh = 1u << 1;
constexpr uint32_t pinCfg(unsigned func, unsigned ma, uint32_t pull) {return pull | (func & 15u) << 2 | ((ma / 2 - 1) & 7u) << 6;}

constexpr uint64_t kCmdDbBase = 0x81c60000ULL, kCmdDbSize = 0x20000;
constexpr uint64_t kAppsRscDrv2 = 0x17a20000ULL;
constexpr uint32_t kTcsOffset = 0xd00;
constexpr unsigned kActiveTcs = 3;

struct Session {
    Region gccLow, gccS4, gccHalt, gccVote, tlmmIrq, tlmmReset, tlmmSpi, wrapper, se, smmu, rsc;
    IOBufferMemoryDescriptor *dmaMem;
    uint64_t dmaPhys;
    int smmuSlot, smmuBank, smmuErr;
    struct geni_spi spi;
    uint8_t *tx, *rx, *events;
    struct fts_bus bus;
    struct fts_chip chip;
    struct fts_touch_core core;
    struct fts_map map;
    uint32_t vals[32];
    uint32_t vddAddr, avddAddr;
    int rpmhRc, rpmhWait;
    unsigned tcs;
    int lastRc, idRc, resetRc, senseRc;
    uint32_t lastLen, xIrq, xGeni;
    uint64_t levelHz[TB_DFS_LEVELS];
    unsigned level, div;
    uint64_t actualHz;
    uint32_t reads, drained, idleWakes, rearms, loggedEvents;
};

int busXfer(void *ctx, const uint8_t *tx, uint8_t *rx, size_t len) {
    Session *s = static_cast<Session *>(ctx);
    int rc = geni_spi_transfer(&s->spi, tx, rx, len, 0);
    if (rc && !s->lastRc) {
        s->lastRc = rc;
        s->lastLen = static_cast<uint32_t>(len);
        s->xIrq = s->spi.snap_irq;
        s->xGeni = s->spi.snap_status;
    }
    return rc;
}
void busDelay(void *, unsigned ms) {IOSleep(ms);}
void busReset(void *ctx, int level) {
    Session *s = static_cast<Session *>(ctx);
    wr32(s->tlmmReset.va, 4, level ? kOutHigh : 0);
}

void fail(unsigned step, int code) {
    if (!native_touch_error) {native_touch_step = step; native_touch_error = code ? code : -1;}
}

void rows(const Session &s) {
    const uint32_t *v = s.vals;
    snprintf(native_touch_rows[0], sizeof native_touch_rows[0],
        "FTS s%u/%u st%u e%d vote%08x h%08x %08x %08x %08x %08x gp%08x",
        native_touch_stage_done, native_touch_stage_req, native_touch_step, native_touch_error,
        v[0], v[1], v[2], v[3], v[4], v[5], v[6]);
    snprintf(native_touch_rows[1], sizeof native_touch_rows[1],
        "FTS p%08x %08x %08x %08x rst%08x irq%08x hw%08x L%u/%u %uHz",
        v[9], v[10], v[11], v[12], v[13], v[14], v[17], s.level, s.div, (unsigned)s.actualHz);
    snprintf(native_touch_rows[2], sizeof native_touch_rows[2],
        "FTS pwr vdd%05x avdd%05x tcs%u rc%d w%d id%02x%02x rc%d rst%d/%u sp4%d ev%02x%02x%02x sense%d",
        s.vddAddr, s.avddAddr, s.tcs, s.rpmhRc, s.rpmhWait, s.chip.id[0], s.chip.id[1], s.idRc, s.resetRc,
        s.chip.reset_attempts, s.chip.spi4_fallback, s.chip.last_event[0], s.chip.last_event[1], s.chip.last_event[2], s.senseRc);
    snprintf(native_touch_rows[3], sizeof native_touch_rows[3],
        "FTS rd%u ev%u in%u mv%u up%u er%u/%02x rdy%u rearm%u c%u %d,%d hid%u irq%u/%u xf%d",
        s.reads, s.drained, s.core.enters, s.core.motions, s.core.leaves, s.core.errors, s.core.last_error[0],
        s.core.readies, s.rearms, native_touch_contacts, native_touch_last_x, native_touch_last_y, native_touch_hid_reports,
        native_touch_irq_stats[1], native_touch_irq_stats[2], s.lastRc);
}
void mark(const Session &s, unsigned step) {native_touch_step = step; rows(s);}

static void (*gTouchSink)(void *);
static void *gTouchSinkContext;

void publish(const Session &s, unsigned count, const fts_point *p) {
    native_touch_seq = native_touch_seq + 1;
    __asm__ volatile("dmb ish" ::: "memory");
    native_touch_count = count;
    for (unsigned i = 0; i < count && i < kPublishSlots; ++i) {
        int x, y;
        fts_map_point(&s.map, p[i].x, p[i].y, &x, &y);
        native_touch_xs[i] = x;
        native_touch_ys[i] = y;
        // HID Touch Screen Contact Identifier must be non-zero (1..10) so active finger 0 never collides with zeroed unused report slots.
        native_touch_ids[i] = p[i].id + 1;
    }
    __asm__ volatile("dmb ish" ::: "memory");
    native_touch_seq = native_touch_seq + 1;
    if (void (*sink)(void *) = __atomic_load_n(&gTouchSink, __ATOMIC_ACQUIRE)) sink(gTouchSinkContext);
}

// fuxi: USB gestures (TAP/SWP control verbs, BootUsbDebugGlue.c mailbox). One synthetic finger (id 10)
// is published through the same arrays and sink as the panel's contacts: down at (x0,y0), moved every 4 ms to (x1,y1) over ms, up.
extern "C" volatile uint32_t fuxi_usb_gesture_seq;
extern "C" volatile int32_t fuxi_usb_gesture_args[5];
volatile uint32_t native_touch_injected;
static void injectContact(bool down, int px, int py) {
    if (px < 0) px = 0; if (px > 1079) px = 1079; if (py < 0) py = 0; if (py > 2399) py = 2399;
    native_touch_seq = native_touch_seq + 1;
    __asm__ volatile("dmb ish" ::: "memory");
    native_touch_count = down ? 1 : 0;
    if (down) {
        native_touch_xs[0] = px * (kHidXMax - 1) / 1079;
        native_touch_ys[0] = py * (kHidYMax - 1) / 2399;
        native_touch_ids[0] = 10;   // HID contact ids are 1..10
    }
    __asm__ volatile("dmb ish" ::: "memory");
    native_touch_seq = native_touch_seq + 1;
    if (void (*sink)(void *) = __atomic_load_n(&gTouchSink, __ATOMIC_ACQUIRE)) sink(gTouchSinkContext);
}
extern "C" void fuxi_sensors_hid_orientation_test(int state);
extern "C" void fuxi_orientation_probe(void);
extern "C" volatile unsigned native_legacy_present_lead_us;
extern "C" volatile uint32_t fuxi_cpu_tune;
extern "C" {
extern uint32_t fuxi_latch_count, fuxi_latch_us[256];
extern volatile uint32_t fuxi_submit_us567[256], fuxi_submit_n567;
extern volatile uint32_t fuxi_phase_us, fuxi_ticks563, fuxi_wake565;
extern volatile uint64_t native_legacy_latch_stats[3];
extern volatile uint8_t native_legacy_cadence[2][1024];
extern volatile uint32_t native_legacy_cadence_n[2];
// Release the forced GPU boost after 250 ms without input. DCVS can
// still request the top level for sustained load or a display wait.
volatile uint32_t fuxi_touch_hold_ms=250;
void fuxi_bench_dark(bool);
}
#include "FuxiWorker572.h"
extern "C" volatile uint32_t fuxi_sync572[4];
static void gestureThread(void *, wait_result_t) {
    struct Sample { uint32_t us, swaps, data[8]; };
    static Sample rows[128];
    Workers572 *workers=nullptr;
    unsigned syncBase[5]={};
    unsigned used=0;
    bool profiling=false, enabled=false;
    uint32_t start571=0;
    auto sample=[&]() {
        uint64_t ns=0; absolutetime_to_nanoseconds(mach_absolute_time(),&ns);
        uint32_t elapsed=uint32_t(ns/1000)-start571;
        if(elapsed>=1000000 || used>=128) { profiling=false; return; }
        Sample &r=rows[used++];
        r.us=elapsed;
        r.swaps=native_legacy_cadence_n[1];
        fuxi_profile571(r.data,workers,used-1);
    };
    uint32_t start=0, base=0, cadenceBase[2]={}; uint64_t darkUntil=0, polls[3]={}; uint32_t ticks=0, submitBase=0;
    uint32_t seen = __atomic_load_n(&fuxi_usb_gesture_seq, __ATOMIC_ACQUIRE);
    for (;;) {
        IOSleep(profiling?8:20);
        if(profiling) sample();
        const uint32_t now = __atomic_load_n(&fuxi_usb_gesture_seq, __ATOMIC_ACQUIRE);
        if(darkUntil && mach_absolute_time()>=darkUntil) {
            darkUntil=0; fuxi_bench_dark(false);
        }
        if (now == seen) continue;
        seen = now;
        const int x0 = fuxi_usb_gesture_args[0], y0 = fuxi_usb_gesture_args[1], x1 = fuxi_usb_gesture_args[2],
                  y1 = fuxi_usb_gesture_args[3];
        if(x0==0x7ffa) {
            enabled=y0==1; profiling=false; used=0;
            if(enabled && !workers) workers=static_cast<Workers572 *>(IOMalloc(sizeof(Workers572)));
            if(!enabled && workers) { IOFree(workers,sizeof(Workers572));workers=nullptr; }
            continue;
        }
        if(x0==0x7ffb) {
            uint64_t timeout=0;
            nanoseconds_to_absolutetime(180000000000ull,&timeout);
            darkUntil=y0==1?mach_absolute_time()+timeout:0;
            fuxi_bench_dark(darkUntil!=0);
            continue;
        }
        if(x0==0x7ffc) {
            if(y0==0) {
                uint32_t end=__atomic_load_n(&fuxi_latch_count,__ATOMIC_ACQUIRE);
                uint32_t first=0,last=0,frames=0,slow=0,worst=0;
                // 20 x 50 ms buckets aligned to the unmodified one-second test.
                char work[21],show[21];
                for(unsigned i=0;i<20;i++) work[i]=show[i]='0';
                work[20]=show[20]=0;
                const uint32_t cursor=__atomic_load_n(&fuxi_submit_n567,__ATOMIC_ACQUIRE);
                if(cursor-submitBase<=256) for(uint32_t i=submitBase;i!=cursor;i++) {
                    uint32_t slot=(__atomic_load_n(&fuxi_submit_us567[i&255],__ATOMIC_RELAXED)-start)/50000;
                    if(slot<20 && work[slot]<'9') ++work[slot];
                }
                char cadence[257];
                if(end-base<=256) for(uint32_t i=base;i!=end;++i) {
                    uint32_t us=__atomic_load_n(&fuxi_latch_us[i&255],__ATOMIC_RELAXED)-start;
                    if(us>1000000) continue;
                    if(us<1000000 && show[us/50000]<'9') ++show[us/50000];
                    if(!frames) first=us;
                    else { unsigned dt=us-last; if(dt>12500) ++slow; if(dt>worst) worst=dt; }
                    cadence[frames]=!frames?'S':char('0'+((us-last+4140)/8280>9?9:(us-last+4140)/8280));
                    last=us; ++frames;
                }
                cadence[frames]=0;
                profiling=false;
                if(workers && used) {
                    unsigned v[4];
                    for(unsigned i=0;i<4;i++) v[i]=__atomic_load_n(&fuxi_sync572[i],__ATOMIC_RELAXED)-syncBase[i];
                    printf("[sync572] attempts=%u clients=%u hw=%u timer=%u n=%u overflow=%u\n",
                           v[0],v[1],v[2],v[3],workers->n,workers->overflow);
                    for(unsigned i=0;i<workers->n;i++) {
                        const auto &w=workers->w[i];
                        if(w.total<500 && !w.name[0]) continue;
                        char a[129]; for(unsigned j=0;j<used;j++) a[j]=char('0'+w.samples[j]);
                        a[used]=0;
                        printf("[worker572] %u %llu %u %s %s\n",w.process,(unsigned long long)w.tid,w.total,a,w.name);
                    }
                }
                for(unsigned j=0;j<used;j++) {
                    const Sample &r=rows[j]; const uint32_t *d=r.data;
                    printf("[ui571] %u %u %u %x %u %u %u %x %u %u\n",r.us,r.swaps-cadenceBase[1],
                           d[0],d[1],d[2],d[3],d[4],d[5],d[6],d[7]);
                }
                used=0;
                printf("[work567] gpu=%s latch=%s\n",work,show);
                unsigned delta[3];
                for(unsigned i=0;i<3;i++) delta[i]=unsigned(__atomic_load_n(&native_legacy_latch_stats[i],__ATOMIC_RELAXED)-polls[i]);
                // Poll counters span the whole diagnostic interval, including
                // time after the one-second FPS window. Keep a matching frame count.
                printf("[window568] latches=%u\n",end-base);
                printf("[wake563] ticks=%u coarse=%u fine=%u overshoot=%u\n",
                       __atomic_load_n(&fuxi_ticks563,__ATOMIC_RELAXED)-ticks,delta[0],delta[1],delta[2]);
                // Capture the same gesture at swap validation and scanout programming.
                for(unsigned k=0;k<2;++k) {
                    const uint32_t count=native_legacy_cadence_n[k]-cadenceBase[k];
                    if(count>256) continue;
                    char stream[257];
                    for(uint32_t j=0;j<count;++j)
                        stream[j]=native_legacy_cadence[k][(cadenceBase[k]+j)&1023];
                    stream[count]=0;
                    printf("[pace560] %s %s\n",k?"swap":"flip",stream);
                }
                printf("[pace524] %s\n",cadence);
                printf("[fps522] frames=%u first=%u last=%u slow=%u worst=%u phase=%u hold=%u\n",
                    frames,first,last,slow,worst,fuxi_phase_us,fuxi_touch_hold_ms);
            } else if(y0>=1000 && y0<=3800 && x1>=200 && x1<=1000) {
                fuxi_phase_us=y0; fuxi_touch_hold_ms=x1;
                const int ms=fuxi_usb_gesture_args[4];
                if(y1>=300 && y1<=2000 && ms>=100 && ms<=500) {
                    __atomic_store_n(&fuxi_wake565,(uint32_t(y1)<<16)|uint32_t(ms),__ATOMIC_RELAXED);
                    printf("[wake565] lead=%d poll=%d\n",int(y1),int(ms));
                }
                printf("[tune522] phase=%u hold=%u\n",fuxi_phase_us,fuxi_touch_hold_ms);
            }
            continue;
        }
        if (x0 == 0x7ffd) {fuxi_cpu_tune = (uint32_t)y0; printf("[fuxi-cf] tune %d\n", y0); continue;}   // fuxi-ctl.py cpu BITS
        if (x0 == 0x7ffe) {native_legacy_present_lead_us = (unsigned)y0; printf("[fuxi-frame-info] presentation times %d us early\n", y0); continue;}   // fuxi-ctl.py lead US
        if (x0 == 0x7fff) {fuxi_sensors_hid_orientation_test(y0); IOSleep(300); fuxi_orientation_probe(); continue;}   // fuxi r392: fuxi-ctl.py orient N
        int ms = fuxi_usb_gesture_args[4];
        if (ms < 16) ms = 16; if (ms > 10000) ms = 10000;
        printf("[fuxi-gesture] (%d,%d)->(%d,%d) %d ms\n", x0, y0, x1, y1, ms);
        // r387: every 4 ms on absolute deadlines (the panel's 240 Hz scan); IOSleep(8) gave under 120 reports a second, so a 120 Hz
        // screen had frames without a move.
        const int steps = ms / 4;
        uint64_t nsStart=0; absolutetime_to_nanoseconds(mach_absolute_time(),&nsStart);
        start=(uint32_t)(nsStart/1000);
        for(unsigned k=0;k<2;++k) cadenceBase[k]=native_legacy_cadence_n[k];
        ticks=__atomic_load_n(&fuxi_ticks563,__ATOMIC_RELAXED);
        for(unsigned i=0;i<3;i++) polls[i]=__atomic_load_n(&native_legacy_latch_stats[i],__ATOMIC_RELAXED);
        submitBase=__atomic_load_n(&fuxi_submit_n567,__ATOMIC_ACQUIRE);
        base=__atomic_load_n(&fuxi_latch_count,__ATOMIC_ACQUIRE);
        if(enabled) {
            if(workers) bzero(workers,sizeof(*workers));
            for(unsigned i=0;i<4;i++) syncBase[i]=__atomic_load_n(&fuxi_sync572[i],__ATOMIC_RELAXED);
        }
        used=0; start571=start; profiling=enabled;
        injectContact(true, x0, y0);
        uint64_t next = mach_absolute_time(), period = 0;
        nanoseconds_to_absolutetime(4000000ull, &period);
        for (int i = 1; i <= steps; ++i) {
            if(profiling && (i&1)) sample();
            next += period;
            assert_wait_deadline((event_t)&fuxi_usb_gesture_args[4], THREAD_UNINT, next);
            thread_block(THREAD_CONTINUE_NULL);
            injectContact(true, x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps);
        }
        injectContact(false, x1, y1);
        native_touch_injected = native_touch_injected + 1;
    }
}

bool snapshot(Session &s) {
    mark(s, 1);
    if (!mapRegion(TB_GCC_BASE + 0x0000, 0x1000, s.gccLow) || !mapRegion(TB_GCC_BASE + 0x18000, 0x1000, s.gccS4) ||
        !mapRegion(TB_GCC_BASE + 0x23000, 0x1000, s.gccHalt) || !mapRegion(TB_GCC_BASE + 0x52000, 0x1000, s.gccVote) ||
        !mapRegion(ftb_tlmm_ctl(FTB_GPIO_IRQ), 0x1000, s.tlmmIrq) || !mapRegion(ftb_tlmm_ctl(FTB_GPIO_RESET), 0x1000, s.tlmmReset) ||
        !mapRegion(ftb_tlmm_ctl(FTB_GPIO_SPI_MISO), 4 * FTB_GPIO_STRIDE, s.tlmmSpi)) {
        fail(1, -12);
        return false;
    }
    uint32_t *v = s.vals;
    v[0] = rd32(s.gccVote.va, TB_GCC_VOTE_ENABLE & 0xfff);
    v[1] = rd32(s.gccHalt.va, TB_HALT_M_AHB & 0xfff);
    v[2] = rd32(s.gccHalt.va, TB_HALT_S_AHB & 0xfff);
    v[3] = rd32(s.gccHalt.va, TB_HALT_CORE & 0xfff);
    v[4] = rd32(s.gccHalt.va, TB_HALT_CORE_2X & 0xfff);
    v[5] = rd32(s.gccS4.va, TB_HALT_S4 & 0xfff);
    v[6] = rd32(s.gccLow.va, TB_GCC_GPLL0_MODE);
    for (unsigned l = 0; l < TB_DFS_LEVELS; ++l) {
        uint32_t cfg = rd32(s.gccS4.va, (TB_S4_RCG + TB_RCG_PERF_CFG(l)) & 0xfff);
        uint32_t m = rd32(s.gccS4.va, (TB_S4_RCG + TB_RCG_PERF_M(l)) & 0xfff);
        uint32_t n = rd32(s.gccS4.va, (TB_S4_RCG + TB_RCG_PERF_N(l)) & 0xfff);
        s.levelHz[l] = tb_dfs_level_hz(cfg, m, n);
    }
    for (unsigned i = 0; i < 4; ++i) v[9 + i] = rd32(s.tlmmSpi.va, i * FTB_GPIO_STRIDE);
    v[13] = rd32(s.tlmmReset.va, 0) | rd32(s.tlmmReset.va, 4) << 16;
    v[14] = rd32(s.tlmmIrq.va, 0) | rd32(s.tlmmIrq.va, 4) << 16;
    // Dynamically allocate the 128 KiB AOP cmd-db scratch copy so kernel __DATA stays compact.
    s.vddAddr = s.avddAddr = 0;
    Region dbw;
    if (mapRegion(kCmdDbBase, kCmdDbSize, dbw)) {
        uint8_t *db = static_cast<uint8_t *>(IOMalloc(kCmdDbSize));
        if (db) {
            for (size_t i = 0; i < kCmdDbSize; i += 4) {
                const uint32_t w = rd32(dbw.va, static_cast<uint32_t>(i));
                memcpy(db + i, &w, 4);
            }
            QcomRpmhResource res;
            if (!qcom_cmd_db_find(db, kCmdDbSize, FTB_VDD_RPMH_RESOURCE, &res)) s.vddAddr = res.address;
            if (!qcom_cmd_db_find(db, kCmdDbSize, FTB_AVDD_RPMH_RESOURCE, &res)) s.avddAddr = res.address;
            IOFree(db, kCmdDbSize);
        }
    }
    return true;
}

int rpmhSend(Session &s, const QcomRscLayout &layout, const uint32_t *addresses, const uint32_t *values, unsigned count) {
    AppsSmmuLock tcsOwner;
    if (!tcsOwner.ready()) return -16;
    QcomRpmhWrite writes[24];
    const uint32_t base = layout.tcs_stride * s.tcs;
    unsigned i = 0;
    for (; i < 1000 && rd32(s.rsc.va, kTcsOffset + base + layout.status) == 0; ++i) IODelay(10);
    if (i == 1000) return -16;
    const unsigned n = qcom_rpmh_active_request(&layout, s.tcs, addresses, values, count, writes, 24);
    if (!n) return -22;
    for (unsigned k = 0; k < n; ++k) wr32(s.rsc.va, kTcsOffset + writes[k].offset, writes[k].value);
    for (i = 0; i < 1000 && !(rd32(s.rsc.va, kTcsOffset + layout.irq_status) & (1u << s.tcs)); ++i) IODelay(10);
    if (i == 1000) s.rpmhWait = -1;
    else if (s.rpmhWait >= 0 && s.rpmhWait < static_cast<int>(i)) s.rpmhWait = static_cast<int>(i);
    const unsigned m = qcom_rpmh_finish(&layout, s.tcs, writes, 24);
    for (unsigned k = 0; k < m; ++k) wr32(s.rsc.va, kTcsOffset + writes[k].offset, writes[k].value);
    return 0;
}

bool powerOn(Session &s) {
    mark(s, 20);
    const uint32_t vdd = s.vddAddr ? s.vddAddr : FTB_VDD_RPMH_ADDR, avdd = s.avddAddr ? s.avddAddr : FTB_AVDD_RPMH_ADDR;
    if (!mapRegion(kAppsRscDrv2, 0x10000, s.rsc)) {fail(20, -12); return false;}
    const QcomRscLayout layout = qcom_rsc_layout(rd32(s.rsc.va, 0));
    constexpr unsigned kCmds = sizeof ftb_power_on_cmds / sizeof ftb_power_on_cmds[0];
    for (unsigned first = 0; first < kCmds && !s.rpmhRc;) {
        const uint32_t rail = ftb_power_on_cmds[first].addr & ~0xffu;
        uint32_t addresses[4], values[4];
        unsigned n = 0;
        for (; first < kCmds && n < 4 && (ftb_power_on_cmds[first].addr & ~0xffu) == rail; ++first, ++n) {
            const uint32_t base = rail == FTB_VDD_RPMH_ADDR ? vdd : rail == FTB_AVDD_RPMH_ADDR ? avdd : rail;
            addresses[n] = base + (ftb_power_on_cmds[first].addr & 0xffu);
            values[n] = ftb_power_on_cmds[first].data;
        }
        s.rpmhRc = rpmhSend(s, layout, addresses, values, n);
    }
    if (s.rpmhRc) {fail(21, s.rpmhRc); return false;}
    IOSleep(FTB_POWER_SETTLE_MS);
    return true;
}

bool enable(Session &s, bool power) {
    mark(s, 2);
    if (power && !powerOn(s)) return false;
    wr32(s.gccVote.va, TB_GCC_GPLL0_ENABLE & 0xfff, rd32(s.gccVote.va, TB_GCC_GPLL0_ENABLE & 0xfff) | 1u);
    for (unsigned i = 0; i < 10000 && !(rd32(s.gccLow.va, TB_GCC_GPLL0_MODE) & (1u << 31)); ++i) IODelay(10);
    s.vals[6] = rd32(s.gccLow.va, TB_GCC_GPLL0_MODE);
    wr32(s.gccVote.va, TB_GCC_VOTE_ENABLE & 0xfff, rd32(s.gccVote.va, TB_GCC_VOTE_ENABLE & 0xfff) | TB_VOTE_ALL);
    auto running = [](uint32_t cbcr) {return !(cbcr & TB_CBCR_CLK_OFF) || (cbcr & 2u);};
    bool ok = false;
    for (unsigned i = 0; i < 2000 && !ok; ++i) {
        ok = running(rd32(s.gccHalt.va, TB_HALT_M_AHB & 0xfff)) && running(rd32(s.gccHalt.va, TB_HALT_S_AHB & 0xfff)) &&
             !(rd32(s.gccHalt.va, TB_HALT_CORE & 0xfff) & TB_CBCR_CLK_OFF) &&
             !(rd32(s.gccHalt.va, TB_HALT_CORE_2X & 0xfff) & TB_CBCR_CLK_OFF) &&
             !(rd32(s.gccS4.va, TB_HALT_S4 & 0xfff) & TB_CBCR_CLK_OFF);
        if (!ok) IODelay(10);
    }
    s.vals[0] = rd32(s.gccVote.va, TB_GCC_VOTE_ENABLE & 0xfff);
    s.vals[1] = rd32(s.gccHalt.va, TB_HALT_M_AHB & 0xfff);
    s.vals[2] = rd32(s.gccHalt.va, TB_HALT_S_AHB & 0xfff);
    s.vals[3] = rd32(s.gccHalt.va, TB_HALT_CORE & 0xfff);
    s.vals[4] = rd32(s.gccHalt.va, TB_HALT_CORE_2X & 0xfff);
    s.vals[5] = rd32(s.gccS4.va, TB_HALT_S4 & 0xfff);
    if (!ok) {fail(2, -110); return false;}
    for (unsigned i = 0; i < 3; ++i) wr32(s.tlmmSpi.va, i * FTB_GPIO_STRIDE, pinCfg(TB_FUNC_QUP1_SE4, 6, kPullDown));
    wr32(s.tlmmSpi.va, 3 * FTB_GPIO_STRIDE, pinCfg(TB_FUNC_QUP1_SE4, 6, kPullUp));
    wr32(s.tlmmReset.va, 4, kOutHigh);
    wr32(s.tlmmReset.va, 0, pinCfg(0, 8, kPullUp) | kOutputEnable);
    wr32(s.tlmmIrq.va, 0, pinCfg(0, 8, kPullUp));
    for (unsigned i = 0; i < 4; ++i) s.vals[9 + i] = rd32(s.tlmmSpi.va, i * FTB_GPIO_STRIDE);
    s.vals[13] = rd32(s.tlmmReset.va, 0) | rd32(s.tlmmReset.va, 4) << 16;
    s.vals[14] = rd32(s.tlmmIrq.va, 0) | rd32(s.tlmmIrq.va, 4) << 16;
    mark(s, 3);
    if (!mapRegion(TB_QUP_WRAPPER_BASE, 0x2000, s.wrapper) || !mapRegion(FTB_SE_BASE, FTB_SE_SIZE, s.se)) {fail(3, -12); return false;}
    s.spi.se = (struct geni_io){reinterpret_cast<void *>(s.se.va), ioRd, ioWr, ioDelayUs};
    s.spi.wrapper = (struct geni_io){reinterpret_cast<void *>(s.wrapper.va), ioRd, ioWr, ioDelayUs};
    int r = geni_spi_read_info(&s.spi);
    s.vals[17] = s.spi.info.qup_hw_version;
    if (r) {fail(3, r); return false;}
    return true;
}

bool prepareDma(Session &s) {
    mark(s, 41);
    s.dmaMem = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
        static_cast<IOOptionBits>(kIODirectionInOut) | static_cast<IOOptionBits>(kIOMemoryPhysicallyContiguous),
        2 * kDmaBytes, 0xfffffff000ULL);
    if (!s.dmaMem || s.dmaMem->prepare() != kIOReturnSuccess) {fail(41, -12); return false;}
    addr64_t seg_len = 0;
    s.dmaPhys = s.dmaMem->getPhysicalSegment(0, &seg_len);
    uint8_t *virt = static_cast<uint8_t *>(s.dmaMem->getBytesNoCopy());
    if (!virt || !s.dmaPhys || seg_len < 2 * kDmaBytes) {fail(42, -14); return false;}
    memset(virt, 0, 2 * kDmaBytes);
    cacheRange(virt, 2 * kDmaBytes, 1);
    if (!mapRegion(TB_APPS_SMMU_BASE, TB_APPS_SMMU_SIZE, s.smmu)) {fail(43, -12); return false;}
    struct smmu_io io = {reinterpret_cast<void *>(s.smmu.va), smmuRd, smmuWr};
    struct smmu_plan plan = smmu_plan_bypass(&io, FTB_QUP_SMMU_SID, s.dmaPhys, 2 * kDmaBytes);
    s.smmuSlot = static_cast<int>(plan.slot);
    s.smmuBank = static_cast<int>(plan.bank);
    if (plan.error) {s.smmuErr = 1; fail(43, -101); return false;}
    if (smmu_configure_bypass(&io, &plan, FTB_QUP_SMMU_SID)) {s.smmuErr = 2; fail(44, -102); return false;}
    s.spi.use_dma = 1;
    s.spi.dma.ctx = nullptr;
    s.spi.dma.clean = dmaClean;
    s.spi.dma.clean_inval = dmaCleanInval;
    s.spi.dma.inval = dmaInval;
    s.spi.dma.tx_virt = virt;
    s.spi.dma.rx_virt = virt + kDmaBytes;
    s.spi.dma.tx_phys = s.dmaPhys;
    s.spi.dma.rx_phys = s.dmaPhys + kDmaBytes;
    s.spi.dma.size = kDmaBytes;
    return true;
}

bool openBus(Session &s, unsigned hz) {
    mark(s, 4);
    s.spi.poll_limit = 400000;
    s.spi.poll_only = 2;
    if (s.spi.info.fifo_disabled && !prepareDma(s)) return false;
    int r = geni_spi_init(&s.spi);
    if (r) {fail(4, r); return false;}
    struct tb_clock_choice choice = {};
    if (tb_choose_clock(s.levelHz, TB_DFS_LEVELS, s.spi.oversampling, hz, &choice)) {fail(5, -22); return false;}
    s.level = choice.level;
    s.div = choice.div;
    s.actualHz = choice.actual_hz;
    r = geni_spi_set_clock(&s.spi, hz, static_cast<unsigned>(choice.sclk_hz), choice.level);
    if (r) {fail(5, r); return false;}
    r = geni_spi_setup(&s.spi, FTB_SPI_MODE, 0);
    if (r) {fail(5, r); return false;}
    return true;
}
}  // namespace

extern "C" void native_touch_set_sink(void (*sink)(void *), void *context) {
    gTouchSinkContext = context;
    __atomic_store_n(&gTouchSink, sink, __ATOMIC_RELEASE);
}

static volatile uint32_t gTouchIrqEvents;
static volatile uint32_t *gTouchPin;
static void touchIrq(void *) {
    if (!(gTouchPin[0xc / 4] & 1)) {native_touch_irq_stats[2] = native_touch_irq_stats[2] + 1; return;}
    gTouchPin[0xc / 4] = 0;
    native_touch_irq_stats[1] = native_touch_irq_stats[1] + 1;
    __atomic_fetch_add(&gTouchIrqEvents, 1, __ATOMIC_RELEASE);
    thread_wakeup((event_t)&gTouchIrqEvents);
}
static bool armTouchIrq(Session &s) {
    gTouchPin = reinterpret_cast<volatile uint32_t *>(s.tlmmIrq.va);
    uint32_t cfg = gTouchPin[0x8 / 4];
    cfg &= ~((7u << 5) | (3u << 2) | (1u << 1) | 1u);
    cfg |= (3u << 5) | (2u << 2) | (1u << 1) | (1u << 4);
    gTouchPin[0x8 / 4] = cfg;
    gTouchPin[0xc / 4] = 0;
    __asm__ volatile("dsb sy" ::: "memory");
    const IOReturn rc = armcpu_spi_attach(32 + FTB_TLMM_SUMMARY_GIC_SPI, false, touchIrq, nullptr, nullptr, nullptr);
    native_touch_irq_stats[3] = static_cast<uint32_t>(rc);
    if (rc) {native_touch_irq_stats[0] = 2; return false;}
    gTouchPin[0x8 / 4] = cfg | 1u;
    native_touch_irq_stats[0] = 1;
    return true;
}
static bool lineLow(const Session &s) {return (rd32(s.tlmmIrq.va, 4) & 1) == 0;}

static void report(const Session &s) {
    rows(s);
    printf("[fuxi-touch] stage %u/%u | %s | %s | %s | %s\n",
           native_touch_stage_done, native_touch_stage_req,
           native_touch_rows[0], native_touch_rows[1], native_touch_rows[2], native_touch_rows[3]);
}

static bool drain(Session &s) {
    for (unsigned round = 0; round < 8; ++round) {
        unsigned count = 0;
        native_touch_loop_step = 2;
        if (fts_read_events(&s.chip, s.events, &count)) {fail(11, FTS_ERR_BUS); return false;}
        ++s.reads;
        if (!count) return true;
        s.drained += count;
        native_touch_valid = native_touch_valid + 1;
        native_touch_loop_step = 3;
        const uint32_t prevContacts = native_touch_contacts;
        if (fts_touch_apply_events(&s.core, s.events, count)) {
            fts_point pts[FTS_SLOTS];
            const unsigned n = fts_touch_contacts(&s.core, pts, FTS_SLOTS);
            native_touch_contacts = n;
            if (n) {native_touch_last_x = pts[0].x; native_touch_last_y = pts[0].y;}
            native_touch_frames = native_touch_frames + 1;
            publish(s, n, pts);
            if ((n != prevContacts) && (s.loggedEvents < 16 || (n >= 2 && s.loggedEvents < 32))) {
                ++s.loggedEvents;
                printf("[fuxi-touch] contact n=%u id0=%d raw=(%d,%d) px=(%d,%d) hid=%u irq=%u multi=%u/%u/%u edge=%u/%u/%u\n",
                       n, n ? (pts[0].id + 1) : 0, native_touch_last_x, native_touch_last_y,
                       ftb_to_pixel_x(native_touch_last_x), ftb_to_pixel_y(native_touch_last_y),
                       native_touch_hid_reports, native_touch_irq_stats[1],
                       native_touch_hid_multi[0], native_touch_hid_multi[1], native_touch_hid_multi[2],
                       native_touch_edge_install[0], native_touch_edge_stats[1], native_touch_edge_stats[2]);
            }
        }
        if (s.core.reset_needed) {
            ++s.rearms;
            s.core.reset_needed = 0;
            s.resetRc = fts_reset(&s.chip);
            s.senseRc = fts_start_sensing(&s.chip);
        }
        if (!lineLow(s)) return true;
    }
    return true;
}

static void touchThread(void *, wait_result_t) {
    thread_set_thread_name(current_thread(), "fuxi-touch");
    Session *s = static_cast<Session *>(IOMallocType(Session));
    if (!s) {fail(0, -12); return;}
    bzero(static_cast<void *>(s), sizeof *s);
    s->idRc = s->resetRc = s->senseRc = 99;
    unsigned stage = native_touch_stage_req, hz = FTB_SPI_HZ, power = 1, tcs = 2, mapFlags = 0;
    PE_parse_boot_argn("fuxi-touch-hz", &hz, sizeof hz);
    if (hz < 100000 || hz > FTB_SPI_HZ) hz = FTB_SPI_HZ;
    PE_parse_boot_argn("fuxi-touch-power", &power, sizeof power);
    PE_parse_boot_argn("fuxi-touch-tcs", &tcs, sizeof tcs);
    s->tcs = tcs < kActiveTcs ? tcs : 2;
    PE_parse_boot_argn("fuxi-touch-map", &mapFlags, sizeof mapFlags);
    s->map = (struct fts_map){FTB_X_MAX, FTB_Y_MAX, kHidXMax, kHidYMax, mapFlags & 7u};
    fts_touch_init(&s->core, 1, FTB_X_MAX, FTB_Y_MAX);
    do {
        if (!snapshot(*s)) break;
        native_touch_stage_done = 1;
        if (stage < 2) break;
        if (!enable(*s, power != 0)) break;
        native_touch_stage_done = 2;
        if (stage < 3) break;
        if (!openBus(*s, hz)) break;
        s->tx = static_cast<uint8_t *>(IOMalloc(FTS_XFER_MAX));
        s->rx = static_cast<uint8_t *>(IOMalloc(FTS_XFER_MAX));
        s->events = static_cast<uint8_t *>(IOMalloc(FTS_FIFO_DEPTH * FTS_EVENT_SIZE));
        if (!s->tx || !s->rx || !s->events) {fail(6, -12); break;}
        s->bus = (struct fts_bus){s, busXfer, busDelay, busReset};
        s->chip = {};
        s->chip.bus = &s->bus;
        s->chip.tx = s->tx;
        s->chip.rx = s->rx;
        mark(*s, 7);
        s->resetRc = fts_reset(&s->chip);
        s->idRc = fts_read_chip_id(&s->chip);
        rows(*s);
        if (s->resetRc) {fail(7, s->resetRc); break;}
        if (s->idRc) {fail(8, s->idRc); break;}
        native_touch_stage_done = 3;
        if (stage < 4) break;
        mark(*s, 9);
        s->senseRc = fts_start_sensing(&s->chip);
        if (s->senseRc) {fail(9, s->senseRc); break;}
        native_touch_stage_done = 4;
        mark(*s, 10);
        unsigned pollOnly = 0;
        PE_parse_boot_argn("fuxi-touch-poll", &pollOnly, sizeof pollOnly);
        const bool irqArmed = !pollOnly && armTouchIrq(*s);
        report(*s);
        printf("[fuxi-touch] ready: irqArmed=%u dma=%d fifo_dis=%d smmu=%d/%d\n",
               irqArmed ? 1u : 0u, s->spi.use_dma, s->spi.info.fifo_disabled, s->smmuSlot, s->smmuBank);
        uint32_t seen = gTouchIrqEvents;
        unsigned tick = 0;
        for (;;) {
            native_touch_loop_step = 1;
            if (irqArmed) {
                // FTM5 is delta-driven and stops asserting IRQ when a finger pauses mid-gesture;
                // emit 60 Hz (16 ms) keepalive reports while contacts are held so SpringBoard's
                // swipe-up-and-pause App Switcher recognizer sees velocity drop to zero promptly.
                const uint32_t waitMs = native_touch_contacts ? 16u : 100u;
                assert_wait_timeout((event_t)&gTouchIrqEvents, THREAD_UNINT, waitMs, kMillisecondScale);
                bool timedOut = false;
                if (gTouchIrqEvents != seen || lineLow(*s)) clear_wait(current_thread(), THREAD_AWAKENED);
                else if (thread_block(THREAD_CONTINUE_NULL) == THREAD_TIMED_OUT) {++s->idleWakes; timedOut = true;}
                seen = gTouchIrqEvents;
                if (!lineLow(*s)) {
                    if (timedOut && native_touch_contacts) {
                        fts_point pts[FTS_SLOTS];
                        const unsigned n = fts_touch_contacts(&s->core, pts, FTS_SLOTS);
                        if (n) publish(*s, n, pts);
                    }
                    if ((++tick & 63) == 0) rows(*s);
                    continue;
                }
            } else {
                IOSleep(pollOnly ? 8 : 10);
            }
            if (!drain(*s)) break;
            if ((++tick & 15) == 0) rows(*s);
        }
    } while (0);
    report(*s);
}

extern "C" void native_touch_probe(void) {
    unsigned stage = 0;
    if (!PE_parse_boot_argn("fuxi-touch", &stage, sizeof stage) || stage < 1 || native_touch_stage_req) return;
    if (stage > 4) stage = 4;
    native_touch_stage_req = stage;
    thread_t thread = nullptr;
    if (kernel_thread_start(touchThread, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);
    else native_touch_error = -12;
    thread_t gesture = nullptr;
    if (kernel_thread_start(gestureThread, nullptr, &gesture) == KERN_SUCCESS) thread_deallocate(gesture);
}
