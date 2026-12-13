// SPDX-License-Identifier: BSD-2-Clause-Patent
// Minimal IR blaster probe for the Xiaomi 13 (fuxi, SM8550): the stock ir-spi device on QUPv3 SE9
// (QUP2 SE1, SE base 0x884000, wrapper 0x8c0000, GIC SPI 583, gpio60=MISO/61=MOSI/62=CLK/63=CS,
// function qup2_se1_l0..l3, 6 mA, no PMIC rail vote). Like Linux ir-spi, the SPI clock is the carrier
// times 16 (38 kHz -> 608 kHz) and every carrier period is 16 bits: a mark is 0xff00 (50% duty,
// MSB first), a space is 0x0000, so one DMA/FIFO transfer plays the whole frame.
//
// `ir-test=<n>` (default unset: the probe never touches hardware):
//   1  send one NEC power frame (addr 0x04, cmd 0x08, a common TV power code), repeated 3x, normal polarity
//   2  same frame with the bitstream inverted (LED polarity is unconfirmed on this board)
//   3  like 1 but force the SE DMA path even when the FIFO interface is usable
//   4  like 2 but force DMA
// The frame is sent from a dedicated thread a few seconds after probe start so the log lines and a
// phone camera / TV in front of the blaster can catch it. After every transfer (and on timeout) MOSI
// (gpio61) is parked as a GPIO output at the idle level so the LED can never stay on.
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <libkern/c++/OSSharedPtr.h>
#include <kern/thread.h>
#include <pexpert/pexpert.h>
#include <string.h>
extern "C" {
#include "GeniSpi.h"
#include "TouchBoard.h"   // GCC/TLMM constants and the DFS clock helpers shared with the touch probe
}
extern "C" bool sm8550_gcc_update32(volatile uint32_t *, uint32_t, uint32_t);

// [0] stage (negative: the step that failed), [1] mode, [2] SE fw/proto, [3] fifo_disabled,
// [4] vote2 readback, [5] DFS level, [6] divider, [7] actual SPI Hz, [8] frame bytes,
// [9] transfers ok, [10] last transfer rc, [11] pin cfg gpio61 before, [12] pin cfg gpio61 after,
// [13] DMA used, [14] SE status after, [15] M IRQ status after
extern "C" {volatile int32_t native_ir_stats[16];}

namespace {
constexpr uint64_t kSeBase = 0x00884000ULL;        // QUP2 SE1 (ir-spi)
constexpr uint64_t kWrapperBase = 0x008c0000ULL;   // QUP2 wrapper
constexpr unsigned kGpioMiso = 60, kGpioMosi = 61;
[[maybe_unused]] constexpr unsigned kGpioClk = 62, kGpioCs = 63;  // configured via pin loop offsets
constexpr unsigned kFuncQup2Se1 = 1;               // qup2_se1_l0..l3 function slot (as QUP1 SE4 touch)
constexpr uint32_t kVote2 = 0x52010;               // gcc vote register for QUP2 (AudioProbe kVote2)
// AudioProbe votes bits 0..4 for wrap2 core + SE0; the s1 branch bit is not recorded anywhere in-tree,
// so vote the whole s0..s7 field (bits 4..11) plus the core bits. Extra SE clock votes are harmless.
constexpr uint32_t kVote2Bits = 0xfffu;
// DFS RCG for wrap2_s1: wrap2_s0 is 0x1e010 (AudioProbe kRcg[1]) and wrap1 RCGs step by 0x138
// (s4 0x184f0 -> s5 0x18628), so s1 is expected at 0x1e148. Levels are logged for verification.
constexpr uint32_t kRcgS1 = 0x1e148;
constexpr unsigned kCarrierHz = 38000, kSpiHz = kCarrierHz * 16;   // 608000
constexpr unsigned kFrameCap = 8192;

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
uint32_t ioRd(void *ctx, uint32_t reg) {return rd32(reinterpret_cast<uintptr_t>(ctx), reg);}
void ioWr(void *ctx, uint32_t reg, uint32_t value) {wr32(reinterpret_cast<uintptr_t>(ctx), reg, value);}
void ioDelayUs(void *, unsigned us) {IODelay(us);}

constexpr uint32_t kPullDown = 1, kPullUp = 3, kOutputEnable = 1u << 9, kOutHigh = 1u << 1;
constexpr uint32_t pinCfg(unsigned func, unsigned ma, uint32_t pull) {return pull | (func & 15u) << 2 | ((ma / 2 - 1) & 7u) << 6;}

void cacheRange(void *p, size_t len, int op) {   // 0 clean, 1 clean+invalidate, 2 invalidate (as FuxiTouchProbe)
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

// NEC frame as carrier periods: leader 9 ms mark / 4.5 ms space, 32 bits LSB-first per byte
// (addr, ~addr, cmd, ~cmd), bit = 562.5 us mark + 562.5/1687.5 us space, final 562.5 us mark.
// Period counts at 38 kHz: 9 ms = 342, 4.5 ms = 171, 562.5 us = 21, 1687.5 us = 64.
unsigned buildNecFrame(uint8_t *out, unsigned cap, bool invert) {
    const uint8_t bytes[4] = {0x04, 0xfb, 0x08, 0xf7};   // addr 0x04, cmd 0x08 (common TV power)
    unsigned n = 0;
    auto periods = [&](unsigned count, bool mark) {
        for (unsigned i = 0; i < count && n + 2 <= cap; ++i) {
            uint16_t word = mark ? 0xff00u : 0x0000u;
            if (invert) word = static_cast<uint16_t>(~word);
            out[n++] = static_cast<uint8_t>(word >> 8);
            out[n++] = static_cast<uint8_t>(word);
        }
    };
    periods(342, true);
    periods(171, false);
    for (uint8_t byte : bytes)
        for (unsigned bit = 0; bit < 8; ++bit) {
            periods(21, true);
            periods((byte >> bit) & 1 ? 64 : 21, false);
        }
    periods(21, true);
    periods(38, false);   // ~1 ms trailing idle so MOSI ends at the idle level
    return n;
}

struct Session {
    Region gccLow, gcc1e, gccVote, tlmm, wrapper, se;
    IOBufferMemoryDescriptor *dmaMem = nullptr;
    struct geni_spi spi;
    unsigned mode = 0;
    bool invert = false;
};

void parkMosi(Session &s) {
    // GPIO output at the idle level: low for normal polarity, high for inverted (LED off either way).
    const uintptr_t pin = s.tlmm.va + (kGpioMosi - kGpioMiso) * TB_GPIO_STRIDE;   // tlmm.va is gpio60's ctl
    wr32(pin, 4, s.invert ? kOutHigh : 0);
    wr32(pin, 0, pinCfg(0, 6, s.invert ? kPullUp : kPullDown) | kOutputEnable);
    native_ir_stats[12] = static_cast<int32_t>(rd32(pin, 0));
}

bool setupClocks(Session &s) {
    if (!mapRegion(TB_GCC_BASE, 0x1000, s.gccLow) || !mapRegion(TB_GCC_BASE + 0x1e000, 0x1000, s.gcc1e) ||
        !mapRegion(TB_GCC_BASE + 0x52000, 0x1000, s.gccVote)) return false;
    if (!sm8550_gcc_update32(reinterpret_cast<volatile uint32_t *>(s.gccVote.va + (TB_GCC_GPLL0_ENABLE & 0xfff)), 0, 1u))
        return false;
    for (unsigned i = 0; i < 10000 && !(rd32(s.gccLow.va, TB_GCC_GPLL0_MODE) & (1u << 31)); ++i) IODelay(10);
    if (!sm8550_gcc_update32(reinterpret_cast<volatile uint32_t *>(s.gccVote.va + (kVote2 & 0xfff)), 0, kVote2Bits))
        return false;
    native_ir_stats[4] = static_cast<int32_t>(rd32(s.gccVote.va, kVote2 & 0xfff));
    IOSleep(2);
    return true;
}

bool setupPins(Session &s) {
    if (!mapRegion(TB_TLMM_BASE + kGpioMiso * TB_GPIO_STRIDE, 4 * TB_GPIO_STRIDE, s.tlmm)) return false;
    // tlmm.va is gpio60's ctl; index the other pins by stride from there.
    native_ir_stats[11] = static_cast<int32_t>(rd32(s.tlmm.va, (kGpioMosi - kGpioMiso) * TB_GPIO_STRIDE));
    for (unsigned i = 0; i < 4; ++i)
        wr32(s.tlmm.va, i * TB_GPIO_STRIDE, pinCfg(kFuncQup2Se1, 6, i == 3 ? kPullUp : kPullDown));
    return true;
}

bool prepareDma(Session &s) {
    s.dmaMem = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
        static_cast<IOOptionBits>(kIODirectionInOut) | static_cast<IOOptionBits>(kIOMemoryPhysicallyContiguous),
        2 * kFrameCap, 0xfffffff000ULL);
    if (!s.dmaMem || s.dmaMem->prepare() != kIOReturnSuccess) return false;
    addr64_t segLen = 0;
    const uint64_t phys = s.dmaMem->getPhysicalSegment(0, &segLen);
    uint8_t *virt = static_cast<uint8_t *>(s.dmaMem->getBytesNoCopy());
    if (!virt || !phys || segLen < 2 * kFrameCap) return false;
    memset(virt, 0, 2 * kFrameCap);
    cacheRange(virt, 2 * kFrameCap, 1);
    // No SMMU programming of our own: the QUP2 wrapper stream is already bypass-mapped by the
    // Bluetooth probe (same wrapper SID). If that assumption is wrong the DMA times out, the
    // engine is cancelled by the driver, and the log shows it; FIFO mode is the fallback.
    s.spi.use_dma = 1;
    s.spi.dma.ctx = nullptr;
    s.spi.dma.clean = dmaClean;
    s.spi.dma.clean_inval = dmaCleanInval;
    s.spi.dma.inval = dmaInval;
    s.spi.dma.tx_virt = virt;
    s.spi.dma.rx_virt = virt + kFrameCap;
    s.spi.dma.tx_phys = phys;
    s.spi.dma.rx_phys = phys + kFrameCap;
    s.spi.dma.size = kFrameCap;
    return true;
}

void irThread(void *, wait_result_t) {
    thread_set_thread_name(current_thread(), "fuxi-ir");
    Session *sp = static_cast<Session *>(IOMallocType(Session));
    if (!sp) {native_ir_stats[0] = -1; return;}
    bzero(static_cast<void *>(sp), sizeof *sp);
    Session &s = *sp;
    s.mode = static_cast<unsigned>(native_ir_stats[1]);
    s.invert = (s.mode == 2 || s.mode == 4);
    const bool forceDma = (s.mode == 3 || s.mode == 4);
    IOSleep(3000);   // let boot settle so the log lines (and the blaster) are easy to catch
    printf("[fuxi-ir] start mode=%u invert=%u forceDma=%u\n", s.mode, s.invert ? 1u : 0u, forceDma ? 1u : 0u);
    do {
        native_ir_stats[0] = 1;
        if (!setupClocks(s)) {native_ir_stats[0] = -1; printf("[fuxi-ir] clock vote failed\n"); break;}
        printf("[fuxi-ir] clocks voted vote2=%08x\n", static_cast<uint32_t>(native_ir_stats[4]));
        native_ir_stats[0] = 2;
        if (!setupPins(s)) {native_ir_stats[0] = -2; printf("[fuxi-ir] pin map failed\n"); break;}
        printf("[fuxi-ir] pins gpio60-63 func=%u (gpio61 cfg was %08x)\n", kFuncQup2Se1,
               static_cast<uint32_t>(native_ir_stats[11]));
        native_ir_stats[0] = 3;
        if (!mapRegion(kWrapperBase, 0x2000, s.wrapper) || !mapRegion(kSeBase, TB_SE_SIZE, s.se)) {
            native_ir_stats[0] = -3; printf("[fuxi-ir] SE map failed\n"); break;
        }
        s.spi.se = (struct geni_io){reinterpret_cast<void *>(s.se.va), ioRd, ioWr, ioDelayUs};
        s.spi.wrapper = (struct geni_io){reinterpret_cast<void *>(s.wrapper.va), ioRd, ioWr, ioDelayUs};
        s.spi.poll_limit = 400000;   // ~400 ms at 1 us polls; one frame is ~50 ms on the wire
        s.spi.poll_only = 1;         // completion polled; no unhandled SE interrupt reaches the GIC
        int r = geni_spi_read_info(&s.spi);
        native_ir_stats[2] = static_cast<int32_t>(s.spi.info.fw_revision);
        native_ir_stats[3] = s.spi.info.fifo_disabled;
        printf("[fuxi-ir] SE info rc=%d proto=%u fifo_disabled=%d tx_depth=%u width=%u qup=%08x\n", r,
               s.spi.info.protocol, s.spi.info.fifo_disabled, s.spi.info.tx_fifo_depth,
               s.spi.info.fifo_width_bits, s.spi.info.qup_hw_version);
        if (r || s.spi.info.protocol != GENI_PROTO_SPI) {native_ir_stats[0] = -3; break;}
        const bool useDma = forceDma || s.spi.info.fifo_disabled;
        native_ir_stats[13] = useDma ? 1 : 0;
        if (useDma && !prepareDma(s)) {native_ir_stats[0] = -4; printf("[fuxi-ir] DMA buffer failed\n"); break;}
        native_ir_stats[0] = 4;
        r = geni_spi_init(&s.spi);
        if (r) {native_ir_stats[0] = -4; printf("[fuxi-ir] geni_spi_init rc=%d\n", r); break;}
        // Pick the DFS level/divider for 608 kHz from the wrap2_s1 RCG levels.
        uint64_t levelHz[TB_DFS_LEVELS];
        const uintptr_t rcg = s.gcc1e.va + (kRcgS1 & 0xfff);
        for (unsigned l = 0; l < TB_DFS_LEVELS; ++l)
            levelHz[l] = tb_dfs_level_hz(rd32(rcg, TB_RCG_PERF_CFG(l)), rd32(rcg, TB_RCG_PERF_M(l)),
                                         rd32(rcg, TB_RCG_PERF_N(l)));
        printf("[fuxi-ir] RCG %05x levels MHz: %llu %llu %llu %llu %llu %llu %llu %llu\n", kRcgS1,
               (unsigned long long)(levelHz[0] / 1000000), (unsigned long long)(levelHz[1] / 1000000),
               (unsigned long long)(levelHz[2] / 1000000), (unsigned long long)(levelHz[3] / 1000000),
               (unsigned long long)(levelHz[4] / 1000000), (unsigned long long)(levelHz[5] / 1000000),
               (unsigned long long)(levelHz[6] / 1000000), (unsigned long long)(levelHz[7] / 1000000));
        struct tb_clock_choice choice = {};
        if (tb_choose_clock(levelHz, TB_DFS_LEVELS, s.spi.oversampling, kSpiHz, &choice)) {
            native_ir_stats[0] = -5; printf("[fuxi-ir] no DFS level for %u Hz\n", kSpiHz); break;
        }
        native_ir_stats[5] = static_cast<int32_t>(choice.level);
        native_ir_stats[6] = static_cast<int32_t>(choice.div);
        native_ir_stats[7] = static_cast<int32_t>(choice.actual_hz);
        r = geni_spi_set_clock(&s.spi, kSpiHz, static_cast<unsigned>(choice.sclk_hz), choice.level);
        if (!r) r = geni_spi_setup(&s.spi, 0, 0);   // mode 0, CS0
        if (r) {native_ir_stats[0] = -5; printf("[fuxi-ir] clock/setup rc=%d\n", r); break;}
        printf("[fuxi-ir] SPI %llu Hz (carrier %llu Hz) level=%u div=%u dma=%u\n", (unsigned long long)choice.actual_hz,
               (unsigned long long)(choice.actual_hz / 16), choice.level, choice.div, useDma ? 1u : 0u);
        uint8_t *frame = static_cast<uint8_t *>(IOMalloc(kFrameCap));
        if (!frame) {native_ir_stats[0] = -6; break;}
        const unsigned frameBytes = buildNecFrame(frame, kFrameCap, s.invert);
        native_ir_stats[8] = static_cast<int32_t>(frameBytes);
        native_ir_stats[0] = 5;
        for (unsigned shot = 0; shot < 3; ++shot) {
            r = geni_spi_transfer(&s.spi, frame, nullptr, frameBytes, 0);
            native_ir_stats[10] = r;
            if (!r) native_ir_stats[9] = native_ir_stats[9] + 1;
            printf("[fuxi-ir] shot %u rc=%d bytes=%u tx_in=%u snap_irq=%08x snap_status=%08x\n", shot, r,
                   frameBytes, s.spi.last_tx_in, s.spi.snap_irq, s.spi.snap_status);
            if (r) break;   // driver already cancelled/aborted the engine on timeout
            IOSleep(45);    // NEC repeat gap
        }
        IOFree(frame, kFrameCap);
        native_ir_stats[14] = static_cast<int32_t>(rd32(s.se.va, SE_GENI_STATUS));
        native_ir_stats[15] = static_cast<int32_t>(rd32(s.se.va, SE_GENI_M_IRQ_STATUS));
        native_ir_stats[0] = native_ir_stats[9] ? 6 : -6;
    } while (0);
    if (s.tlmm.va) parkMosi(s);
    printf("[fuxi-ir] done stage=%d ok=%d last_rc=%d se_status=%08x m_irq=%08x mosi_cfg=%08x\n",
           native_ir_stats[0], native_ir_stats[9], native_ir_stats[10],
           static_cast<uint32_t>(native_ir_stats[14]), static_cast<uint32_t>(native_ir_stats[15]),
           static_cast<uint32_t>(native_ir_stats[12]));
}
}  // namespace

extern "C" void fuxi_ir_probe(void) {
    unsigned mode = 0;
    if (!PE_parse_boot_argn("ir-test", &mode, sizeof mode) || mode < 1 || mode > 4) return;
    if (native_ir_stats[1]) return;
    native_ir_stats[1] = static_cast<int32_t>(mode);
    thread_t thread = nullptr;
    if (kernel_thread_start(irThread, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);
    else native_ir_stats[0] = -1;
}
