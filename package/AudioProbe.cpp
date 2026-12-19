// SPDX-License-Identifier: BSD-2-Clause-Patent
// fuxi (Xiaomi 13), from UniXNU-sheng package/AudioProbe.cpp (https://unixnu.com/zh/porting/power section 3), 2026-11-13. The DSP,
// LPASS, secondary MI2S (gpio121-124), SMMU streams and microphone path are the SoC's and unchanged. fuxi's own: two CS35L41
// (FuxiCs35l41.h) on QUP2 SE0 only (gpio0/1; T 0x42 slot 0, B 0x40 slot 1), reset lines gpio182 and gpio183, and "fuxi audio:" log rows.
// Speaker playback on the sheng board (boot argument sheng-audio, bits: 1 serve, 2 play a test tone first, 4 bring up the microphone
// path, 8 press the power button once at 150 s for the lock sound; needs sheng-adsp=2). One kernel thread brings the path up in order:
//   1  pass-through stream mapping in the apps SMMU for the DSP's audio streams, and the DSP's period buffers
//   2  pins: secondary MI2S to the LPASS function, the two amplifier I2C buses, the shared amplifier reset (low 2 ms, then high)
//   3  QUP clocks and the two GENI I2C engines (QUP1 SE5, QUP2 SE0) at 400 kHz from the 19.2 MHz DFS level
//   4  the six CS35L43 amplifiers: identity and configuration (ShengCs35l43.c)
//   5  the audio DSP: "adsp_apps" packet router channel, framework readiness, speaker device and playback stream graphs
//      (ShengAudioReach.c), buffer mapping
//   6  the audio service (ShengAudioService.cpp) that iOS's audio server plug-in opens; with sheng-audio=2 a 750 Hz test tone plays first
//      for sheng-audio-tone-ms (default 1500), attenuated by sheng-audio-atten dB (default 30)
// Then the thread serves the plug-in: on start it powers the amplifiers up, prepares and starts both graphs and keeps four 10 ms
// periods queued at the DSP, each copied from the shared playback ring (ShengAudioAbi.h) as the previous one returns; on stop it stops
// the graphs and powers the amplifiers down. Once the microphone test passed, input requests start and stop the capture graphs the same
// way, and each returned capture period is copied into the shared capture ring. Waiting happens only on this thread: the DSP thread's
// callbacks copy each answer into a ring and wake it.
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <libkern/c++/OSSharedPtr.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>
#include <string.h>
extern "C" {
#include "ShengAdsp.h"
#include "ShengGpr.h"
#include "ShengAudioReach.h"
#include "FuxiCs35l41.h"
#include "GeniI2c.h"
#include "TouchBoard.h"
#include "SmmuBypass.h"
#include "QcomRpmh.h"
#include "ShengAudioAbi.h"
}
#include "AppsSmmuLock.h"
#include <IOKit/IOService.h>
#include <libkern/OSKextLib.h>
#include <mach/kmod.h>

extern kmod_info_t g_kernel_kmod_info;
extern "C" void native_audio_service_static_init(void) __asm__("__GLOBAL__sub_I_ShengAudioService.cpp");
extern "C" void sheng_audio_service_start(void);
extern "C" bool sm8550_gcc_update32(volatile uint32_t *, uint32_t, uint32_t);

extern "C" ShengAdspChannel *sheng_adsp_channel(const char *, uint32_t, uint32_t, int, const ShengAdspClient *, void *);
extern "C" int sheng_adsp_send(ShengAdspChannel *, const void *, uint32_t);
// [0] stage (see the list above, x10 for sub-steps, 60 serving; negative: the step that failed), [1] last DSP status, [2] DSP
// answers, [3] buffer map handle, [4] periods sent, [5] periods returned, [6] amplifiers identified (bit per amplifier),
// [7] amplifiers with the PLL locked, [8] amplifiers reporting errors, [9] SMMU result (bit per stream, or an error code << 8),
// [10] bus 0 engine (proto << 24 | clock config), [11] bus 1 engine, [12] last opcode received, [13] I2C failures,
// [14] output starts | stops << 16, [15] ms from start to serving
extern "C" {volatile int32_t native_audio_stats[16];}
extern "C" {volatile int32_t native_audio_passed;}   // buffer answers command() passed on to handle()
// Per amplifier: device id, revision, EINT1, EINT2 while playing.
extern "C" {volatile uint32_t native_audio_amps[CS35_AMPS][4];}
// The microphone path (sheng-audio bit 2, after the speaker graphs): [0] stage (positive progress, negative the step that failed), [1] last PRM
// status, [2] codec rail (bit 0 found, bit 1 voted), [3] TX SoundWire master version, [4] its link status, [5] device status register
// (2 bits per device number), [6] device 1 id bytes 5..4 | 3..0 low word, [7] high word, [8] the codec's efuse register, [9] its chip
// id registers, [10] TX macro MCLK control, [11] VA macro MCLK control, [12] master interrupt status, [13] component parameters,
// [14] reads that timed out, [15] ms the stage took
extern "C" {volatile int32_t native_mic_stats[16];}
// After the TX master start: TX macro 0x0/0x4/0x8/0x90, VA macro 0x0/0x4/0x80, master 0x4/0x18/0x1044/0x104c/0x5060/0x5064/0x5000, the TX
// SoundWire clock pin configuration, the slew register
extern "C" {volatile uint32_t native_mic_regs[16];}
extern "C" {volatile uint64_t native_audio_pa;}   // the DSP period buffer

namespace {
constexpr uint32_t kIntentSize = 512, kIntentCount = 20, kRing = 16, kMessage = 128;
constexpr uint32_t kPort = 0x2001;                   // our GPR port; every answer comes back to it
constexpr uint32_t kRate = SHENG_AUDIO_RATE, kChannels = SHENG_AUDIO_OUT_CHANNELS, kPeriodFrames = SHENG_AUDIO_PERIOD_FRAMES;
constexpr uint32_t kPeriodBytes = kPeriodFrames * kChannels * 2, kSlots = 8, kBufferBytes = 64 * 1024, kRingFrames = SHENG_AUDIO_RING_FRAMES;
// kLeadFrames: initial write-ahead lead for the HAL plug-in (60 ms). With fuxi's RT IO thread (pri 97, tc=1,
// 1 gap over 16,990 writes), 60 ms keeps audio responsive (~80 ms with safety offset) while syncPlayback() still
// dynamically raises lead_frames if the DSP queue ever needs more headroom.
constexpr uint32_t kInFlight = 4, kLeadFrames = 6 * kPeriodFrames, kKeepMs = 5000;
// Capture periods (mono) live in the second half of the DSP buffer; the microphone graphs start in this order and stop in reverse.
constexpr uint32_t kCapBytes = kPeriodFrames * 2, kCapOffset = 32 * 1024, kCapSlots = 8;
const uint32_t kMicUp[2] = {AR_SG_MIC, AR_SG_CAPTURE}, kMicDown[2] = {AR_SG_CAPTURE, AR_SG_MIC};
constexpr uint64_t kGcc = 0x00100000ULL, kTlmm = 0x0f100000ULL, kSmmu = 0x15000000ULL;
constexpr uint64_t kSe[2] = {0x00a94000ULL, 0x00880000ULL};
// GCC (gcc-sm8550.c): vote registers and bits, branch halt registers, the engines' DFS clock sources.
constexpr uint32_t kVote1 = 0x52008, kVote1Bits = (1u << 18) | (1u << 19) | (1u << 20) | (1u << 21) | (1u << 27);
constexpr uint32_t kVote2 = 0x52010, kVote2Bits = 0x1fu;
constexpr uint32_t kHalts[] = {0x2327c, 0x23280, 0x23284, 0x23294, 0x1861c, 0x233cc, 0x233d0, 0x233d4, 0x23004, 0x1e004};
constexpr uint32_t kRcg[2] = {0x18628, 0x1e010};
// TLMM pins: secondary MI2S (function 1, 8 mA), I2C (function 2, pull-up), amplifier reset.
constexpr unsigned kI2sPins[] = {121, 122, 123, 124}, kI2cPins[] = {0, 1}, kResetPins[] = {182, 183};
constexpr uint16_t kStreams[] = {0x1001, 0x1081, 0x1061};
// GENI I2C at 400 kHz from 19.2 MHz (i2c-qcom-geni.c): divider 2, high 5, low 11, cycle 22.
constexpr uint32_t kSclCounters = 5u << 20 | 11u << 10 | 22u, kClkCfg = 2u << 4 | 1u;
const int16_t kSine[64] = {0, 3212, 6393, 9512, 12539, 15446, 18204, 20787, 23170, 25329, 27245, 28898, 30273, 31356, 32137, 32609,
    32767, 32609, 32137, 31356, 30273, 28898, 27245, 25329, 23170, 20787, 18204, 15446, 12539, 9512, 6393, 3212, 0, -3212, -6393, -9512,
    -12539, -15446, -18204, -20787, -23170, -25329, -27245, -28898, -30273, -31356, -32137, -32609, -32767, -32609, -32137, -31356, -30273,
    -28898, -27245, -25329, -23170, -20787, -18204, -15446, -12539, -9512, -6393, -3212};

struct Region {OSSharedPtr<IOMemoryMap> keep; uintptr_t va = 0;};
bool mapRegion(uint64_t phys, uint64_t length, Region &region, IOOptionBits cache = kIOMapInhibitCache) {
    IODeviceMemory *memory = IODeviceMemory::withRange(phys, length);
    if (!memory) return false;
    region.keep = OSSharedPtr<IOMemoryMap>(memory->map(kIOMapAnywhere | cache), OSNoRetain);
    memory->release();
    region.va = region.keep ? static_cast<uintptr_t>(region.keep->getVirtualAddress()) : 0;
    return region.va != 0;
}
uint32_t rd32(uintptr_t base, uint32_t reg) {return *reinterpret_cast<volatile uint32_t *>(base + reg);}
void wr32(uintptr_t base, uint32_t reg, uint32_t value) {
    *reinterpret_cast<volatile uint32_t *>(base + reg) = value;
    __asm__ volatile("dsb sy" ::: "memory");
}
void cacheClean(const void *p, size_t len) {
    uint64_t ctr;
    __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    const size_t line = 4u << ((ctr >> 16) & 15);
    for (uintptr_t a = reinterpret_cast<uintptr_t>(p) & ~(line - 1), end = reinterpret_cast<uintptr_t>(p) + len; a < end; a += line)
        __asm__ volatile("dc cvac, %0" :: "r"(a) : "memory");
    __asm__ volatile("dsb sy" ::: "memory");
}
// On fuxi, gDramBase = 0x8c0000000 so low-DRAM period buffer 0xd0000000 is outside is_dram_addr()/pa_valid(),
// and XNU maps kIOMapWriteCombineCache as Device-GRE. Neither memset (DC ZVA) nor memcpy (unaligned STP/STR)
// is legal on ARMv8 Device memory (round 24 panicked here); use strictly aligned volatile stores.
void zeroDevice(volatile uint8_t *dst, size_t len) {
    for (; len && ((uintptr_t)dst & 7); --len) *dst++ = 0;
    for (; len >= 8; len -= 8, dst += 8) *reinterpret_cast<volatile uint64_t *>(dst) = 0;
    for (; len; --len) *dst++ = 0;
    __asm__ volatile("dsb sy" ::: "memory");
}
void copyToDevice(volatile uint8_t *dst, const void *srcPtr, size_t len) {
    const uint8_t *src = static_cast<const uint8_t *>(srcPtr);
    for (; len && ((uintptr_t)dst & 7); --len) *dst++ = *src++;
    for (; len >= 8; len -= 8, dst += 8, src += 8) {
        uint64_t word;
        memcpy(&word, src, sizeof word);
        *reinterpret_cast<volatile uint64_t *>(dst) = word;
    }
    for (; len; --len) *dst++ = *src++;
}
uint32_t ioRd(void *ctx, uint32_t reg) {return rd32(reinterpret_cast<uintptr_t>(ctx), reg);}
void ioWr(void *ctx, uint32_t reg, uint32_t value) {wr32(reinterpret_cast<uintptr_t>(ctx), reg, value);}
uint32_t smmuRd(void *ctx, unsigned o) {return rd32(reinterpret_cast<uintptr_t>(ctx), o);}
void smmuWr(void *ctx, unsigned o, uint32_t v) {wr32(reinterpret_cast<uintptr_t>(ctx), o, v);}
int32_t smmuErrorCode(const char *e) {
    static const char *const names[] = {"SMMU AArch64 stage 1 unsupported", "DMA exceeds SMMU address width", "unsupported SMMU geometry",
        "conflicting stream mapping", "reserved context bank is not a bypass bank", "no free stream-match group",
        "SMMU bypass bank readback", "SMMU stream context readback", "SMMU stream mapping readback", "no free context bank", "bad window",
        "SMMU window bank readback", "SMMU window stream readback"};
    for (unsigned i = 0; i < sizeof names / sizeof *names; ++i) if (strcmp(e, names[i]) == 0) return static_cast<int32_t>(i) + 1;
    return 99;
}
uint64_t nowMs() {uint64_t ns; absolutetime_to_nanoseconds(mach_absolute_time(), &ns); return ns / 1000000;}
void fail(int step) {native_audio_stats[0] = -step;}
void stage(int step) {native_audio_stats[0] = step;}

struct Audio {
    Region gccLow, gcc18, gcc1e, gcc23, gccVote, smmu, se[2];
    Region pins[16];
    unsigned pinCount;
    GeniI2c bus[2];
    OSSharedPtr<IOBufferMemoryDescriptor> buffer;
    uint8_t *bufferVa;
    uint64_t bufferPa;
    Region low;
    uint64_t dspAddr;   // the buffer as the DSP takes it
    ShengAdspChannel *channel;
    IOLock *lock;
    IOSimpleLock *ringLock;
    struct {uint32_t length; uint8_t data[kMessage];} ring[kRing];
    uint32_t ringHead, ringCount, token, handle;
    volatile uint32_t up;
    uint32_t toneMs, atten, mode;
    // The shared memory of the service (ShengAudioAbi.h).
    OSSharedPtr<IOBufferMemoryDescriptor> control, outRing, inRing;
    ShengAudioControl *ctl;
    int16_t *out;
    volatile uint32_t want;            // ShengAudioOutputRunning / ShengAudioInputRunning as the plug-in asks
    volatile uint32_t reqSeq;          // incremented on every sheng_audio_request() to wake serve() immediately
    volatile uint32_t serving;         // the service accepts requests
    bool running, statusRead, tone;
    uint64_t next, done, first;        // playback periods: next to send, returned so far, the first of this run (all absolute)
    uint64_t stopAsked;                // ms when the plug-in stopped output; the path stays up kKeepMs longer
    uint32_t inFlight;
    // Capture for the plug-in's input stream, once the microphone test passed: periods read from the DSP land in the capture ring at
    // capPos, which advances by the frames each one carries (both directions share one clock); syncCapture moves it when the DSP's clock
    // drifts from the host's.
    int16_t *in;
    bool micReady, capturing;
    uint64_t capNext, capDone, capPos;   // capture periods asked and returned; the timeline frame the next captured sample goes to
    uint32_t capInFlight;
};
Audio gAudio;

// DSP thread: copy and wake, nothing else.
void dspState(void *, int up) {
    __atomic_store_n(&gAudio.up, up ? 1u : 0u, __ATOMIC_RELEASE);
    IOLockWakeup(gAudio.lock, &gAudio.ringCount, false);
}
void dspReceive(void *, const uint8_t *data, uint32_t length) {
    IOSimpleLockLock(gAudio.ringLock);
    if (gAudio.ringCount < kRing) {
        auto &slot = gAudio.ring[(gAudio.ringHead + gAudio.ringCount) % kRing];
        slot.length = length < kMessage ? length : kMessage;
        memcpy(slot.data, data, slot.length);
        gAudio.ringCount++;
    }
    IOSimpleLockUnlock(gAudio.ringLock);
    IOLockWakeup(gAudio.lock, &gAudio.ringCount, false);
}
// The next answer, waiting up to ms; false on timeout (or immediately when seenReq changes in serve()).
bool nextAnswer(ArAnswer &a, uint32_t ms, const uint32_t *seenReq = nullptr) {
    const uint64_t end = nowMs() + ms;
    for (;;) {
        uint8_t data[kMessage];
        uint32_t length = 0;
        IOSimpleLockLock(gAudio.ringLock);
        if (gAudio.ringCount) {
            auto &slot = gAudio.ring[gAudio.ringHead];
            length = slot.length;
            memcpy(data, slot.data, length);
            gAudio.ringHead = (gAudio.ringHead + 1) % kRing;
            gAudio.ringCount--;
        }
        IOSimpleLockUnlock(gAudio.ringLock);
        if (length) {
            if (ar_parse(data, length, &a) == ArBad) continue;
            native_audio_stats[2] = native_audio_stats[2] + 1;
            native_audio_stats[12] = (int32_t)a.opcode;
            return true;
        }
        if (seenReq && __atomic_load_n(&gAudio.reqSeq, __ATOMIC_ACQUIRE) != *seenReq) return false;
        const uint64_t now = nowMs();
        if (now >= end) return false;
        uint64_t deadline;
        clock_interval_to_deadline((uint32_t)(end - now), kMillisecondScale, &deadline);
        IOLockLock(gAudio.lock);
        if (!gAudio.ringCount && (!seenReq || __atomic_load_n(&gAudio.reqSeq, __ATOMIC_ACQUIRE) == *seenReq))
            IOLockSleepDeadline(gAudio.lock, &gAudio.ringCount, deadline, THREAD_UNINT);
        IOLockUnlock(gAudio.lock);
        if (seenReq && __atomic_load_n(&gAudio.reqSeq, __ATOMIC_ACQUIRE) != *seenReq) return false;
    }
}
bool send(const uint8_t *packet, uint32_t length) {return length && sheng_adsp_send(gAudio.channel, packet, length) == 0;}
// Sends an APM command and waits for its basic result (or, for the map, the handle).
// Buffer answers that arrive while a command waits for its result belong to the running streams: once the service runs they go to handle()
// ([audio-sync] passed=). Dropping them (until i537) left inFlight / capInFlight counting buffers the DSP had returned, so every graph
// command during playback or capture shrank the DSP's queue until the stream starved: the stutter of playback and recordings.
void handle(const ArAnswer &a);
bool command(uint32_t length, const uint8_t *packet, uint32_t opcode) {
    if (!send(packet, length)) return false;
    ArAnswer a;
    const uint64_t end = nowMs() + 2000;
    while (nowMs() < end) {
        if (!nextAnswer(a, 2000)) break;
        if (a.opcode == AR_OP_MEM_MAP_DONE && opcode == AR_OP_MEM_MAP) {gAudio.handle = a.handle; native_audio_stats[3] = (int32_t)a.handle; return true;}
        if (a.opcode == GPR_OP_BASIC_RESULT && a.result_opcode == opcode) {native_audio_stats[1] = (int32_t)a.status; return a.status == 0;}
        if ((a.opcode == AR_OP_PRM_REQUEST_DONE && opcode == AR_OP_PRM_REQUEST) || (a.opcode == AR_OP_PRM_RELEASE_DONE && opcode == AR_OP_PRM_RELEASE)) {
            native_mic_stats[1] = (int32_t)a.status;
            return a.status == 0;
        }
        if (gAudio.serving && (a.opcode == AR_OP_WRITE_DONE || a.opcode == AR_OP_READ_DONE)) {
            handle(a);
            native_audio_passed = native_audio_passed + 1;
        }
    }
    native_audio_stats[1] = -60;
    return false;
}

// fuxi: after a failed transfer (a NACK leaves the command active: the next one raised M_CMD_OVERRUN, probe of 2026-11-13) the engine
// is brought back to idle the way the GENI I2C driver does it (geni_i2c_abort_xfer / geni_i2c_stop_xfer): cancel, and abort if the
// cancel is not acknowledged within 10 ms; then every status bit is cleared.
void recoverBus(unsigned b) {
    const uintptr_t se = gAudio.se[b].va;
    auto waitBit = [se](uint32_t bit) {
        for (unsigned i = 0; i < 500; ++i) {if (rd32(se, GENI_M_IRQ_STATUS) & bit) return true; IODelay(20);}
        return false;
    };
    const uint32_t before = rd32(se, GENI_M_IRQ_STATUS);
    wr32(se, GENI_M_CMD_CTRL, GENI_CMD_CTRL_CANCEL);
    bool ok = waitBit(GENI_M_CMD_CANCEL);
    if (!ok) {wr32(se, GENI_M_CMD_CTRL, GENI_CMD_CTRL_ABORT); ok = waitBit(GENI_M_CMD_ABORT);}
    wr32(se, GENI_M_IRQ_CLEAR, 0xffffffffu);
    gAudio.bus[b].phase = GeniIdle;
    if (native_audio_stats[13] <= 12) IOLog("fuxi audio i2c: bus %u recovered (%s), M_IRQ was %#x now %#x\n", b, ok ? "acknowledged" : "no answer",
                                            before, rd32(se, GENI_M_IRQ_STATUS));
}

// One I2C transfer on bus b, waiting by polling (20 us steps, 20 ms per stage of the timeout ladder).
bool transfer(unsigned b, uint8_t address, const Cs35Action &act, uint32_t *value) {
    GeniI2c &g = gAudio.bus[b];
    g.address = address;
    const int started = act.read_length ? geni_i2c_start_read_bytes(&g, act.bytes, act.length, act.read_length)
                                        : geni_i2c_start_write_bytes(&g, act.bytes, act.length);
    if (started) return false;
    for (int stageLeft = 3; stageLeft > 0; ) {
        for (unsigned i = 0; i < 1000; ++i) {
            const int r = geni_i2c_poll(&g);
            if (r == GeniDone) {if (value) *value = cs35_wire_value(g.rx); return true;}
            if (r == GeniFailed) {
                native_audio_stats[13] = native_audio_stats[13] + 1;
                if (native_audio_stats[13] <= 12)   // fuxi probe: why the engine gave up
                    IOLog("fuxi audio i2c: addr %#x len %u read %u failed: error %u M_IRQ %#x phase %u done %u failed %u\n", address,
                          act.length, act.read_length, g.error, g.error_status, g.phase, g.done, g.failed);
                recoverBus(b);
                return false;
            }
            IODelay(20);
        }
        const int r = geni_i2c_timeout(&g);
        if (r != GeniPending) break;
        --stageLeft;
    }
    native_audio_stats[13] = native_audio_stats[13] + 1;
    if (native_audio_stats[13] <= 12)
        IOLog("fuxi audio i2c: addr %#x len %u read %u timed out: error %u M_IRQ %#x\n", address, act.length, act.read_length, g.error, g.error_status);
    recoverBus(b);
    return false;
}
// Runs a program on one amplifier; false on the first failed transfer.
bool runProgram(unsigned amp, const Cs35Step *steps, unsigned count, Cs35Run &run) {
    const unsigned b = 1;                    // fuxi: both amplifiers on QUP2 SE0
    const uint8_t address = cs35_address(amp);
    cs35_run_start(&run, steps, count);
    for (;;) {
        Cs35Action act;
        const int k = cs35_run_next(&run, &act);
        if (k == Cs35Finished) return true;
        if (k == Cs35Wait) {IOSleep(act.delay_ms); continue;}
        uint32_t value = 0;
        if (!transfer(b, address, act, &value)) return false;
        cs35_run_result(&run, value);
    }
}

// The DSP's audio streams in pass-through (the bypass bank the storage and touch drivers share). Programming a translating context for
// them reset the board every time (i496 to i502, whatever bank or table): the hypervisor does not let the kernel translate them.
bool setupSmmu() {
    if (!mapRegion(kSmmu, TB_APPS_SMMU_SIZE, gAudio.smmu)) return false;
    AppsSmmuLock smmuLock;
    struct smmu_io io = {reinterpret_cast<void *>(gAudio.smmu.va), smmuRd, smmuWr};
    int32_t result = 0;
    for (unsigned i = 0; i < sizeof kStreams / sizeof *kStreams; ++i) {
        struct smmu_plan plan = smmu_plan_bypass(&io, kStreams[i], gAudio.bufferPa, kBufferBytes);
        const char *e = plan.error ? plan.error : smmu_configure_bypass(&io, &plan, kStreams[i]);
        if (!e) result |= 1 << i;
        else if (!(result >> 8)) result |= smmuErrorCode(e) << 8;
    }
    native_audio_stats[9] = result;
    return (result & 1) != 0;
}

// The DSP takes 32-bit buffer addresses (its client hands it 32-bit IOVAs; i491 to i495: a buffer above 4 GiB was refused with status 1),
// and every page the kernel owns lies above 4 GiB. The buffer is 64 KiB of low DRAM the UEFI memory map leaves conventional and nothing
// uses after boot (the gap 0xCCF80000 to 0xD8000000; sheng-audio-pa moves it), mapped write-combined (normal non-cacheable: memset and
// memcpy need normal memory). The DSP takes it as address | stream index << 32: index 1 of the audio streams (0x1001 & 0xf), as its
// client sends it; i491 to i495 sent a 36-bit address, whose upper word the DSP read as stream 8 and refused with status 1.
constexpr uint64_t kLowBuffer = 0xd0000000ULL;
}  // namespace
extern "C" unsigned long gPhysBase, gPhysSize;                         // osfmk/arm64: the kernel's physical window
extern "C" uint64_t kvtophys(uint64_t va);
extern "C" int native_ram_block_gpu_addon(const uint8_t **, uint64_t *);
namespace {
uint64_t gAddonBytes;
uint64_t fuxiAddonPa() {
    const uint8_t *addon = nullptr;
    if (!native_ram_block_gpu_addon(&addon, &gAddonBytes) || !addon) {gAddonBytes = 0; return 0;}
    return kvtophys(reinterpret_cast<uint64_t>(addon));
}
uint64_t fuxiAddonBytes() {return gAddonBytes;}
bool setupBuffer() {
    uint64_t pa = kLowBuffer;
    PE_parse_boot_argn("audio-pa", &pa, sizeof pa);
    if ((pa & 0xfff) || pa + kBufferBytes > 0x100000000ULL) return false;
    // fuxi: the buffer must be memory nobody owns after boot. Refuse it inside the kernel's physical window (gPhysBase/gPhysSize) or
    // the boot image's GPU addon (NativeRamBlock, boot memory the loader placed), and say where those are.
    {
        const uint64_t addonPa = fuxiAddonPa(), addonEnd = addonPa + fuxiAddonBytes();
        const bool inKernel = pa < gPhysBase + gPhysSize && gPhysBase < pa + kBufferBytes;
        const bool inAddon = addonPa && pa < addonEnd && addonPa < pa + kBufferBytes;
        IOLog("fuxi audio: period buffer %#llx: kernel window %#llx+%#llx%s, addon %#llx..%#llx%s\n", pa, (unsigned long long)gPhysBase,
              (unsigned long long)gPhysSize, inKernel ? " OVERLAPS" : "", addonPa, addonEnd, inAddon ? " OVERLAPS" : "");
        if (inKernel || inAddon) return false;
    }
    if (!mapRegion(pa, kBufferBytes, gAudio.low, kIOMapWriteCombineCache)) return false;
    gAudio.bufferPa = pa;
    gAudio.dspAddr = pa | 1ull << 32;
    gAudio.bufferVa = reinterpret_cast<uint8_t *>(gAudio.low.va);
    native_audio_pa = gAudio.bufferPa;
    zeroDevice(gAudio.bufferVa, kBufferBytes);
    return true;
}

bool setupPins() {
    auto pin = [](unsigned gpio) -> uintptr_t {
        if (gAudio.pinCount >= 16 || !mapRegion(kTlmm + tb_tlmm_ctl(gpio), 0x1000, gAudio.pins[gAudio.pinCount])) return 0;
        return gAudio.pins[gAudio.pinCount++].va;
    };
    {   // fuxi probe: what the boot loader left on the bus and reset pins (TLMM ctl, io: bit 0 the input level)
        static const unsigned look[] = {0, 1, 182, 183, 98, 99};
        for (unsigned g : look) {
            Region r;
            if (mapRegion(kTlmm + tb_tlmm_ctl(g), 0x1000, r)) IOLog("fuxi audio pins: gpio%u ctl %#x io %#x (before)\n", g, rd32(r.va, 0), rd32(r.va, 4));
        }
    }
    for (unsigned g : kI2sPins) {uintptr_t p = pin(g); if (!p) return false; wr32(p, 0, 1u << 2 | 3u << 6);}
    for (unsigned g : kI2cPins) {uintptr_t p = pin(g); if (!p) return false; wr32(p, 0, 2u << 2 | 0u << 6 | 3u);}
    uintptr_t reset[2];
    for (unsigned i = 0; i < 2; ++i) {
        if (!(reset[i] = pin(kResetPins[i]))) return false;
        wr32(reset[i], 4, 0);                // output low
        // GPIO, output enabled, 2 mA, no pull. fuxi: gpio182/183 are eGPIOs (ctl bit 11 egpio_present): until EGPIO_ENABLE (bit 12,
        // pinctrl-msm egpio_enable) is set the LPASS island owns the pin, and the probe of 2026-11-13 read the line low while the TLMM
        // drove it high - both amplifiers stayed in reset and NACKed every address.
        wr32(reset[i], 0, 1u << 12 | 1u << 9);
    }
    IOSleep(2);
    for (uintptr_t r : reset) wr32(r, 4, 1u << 1);   // release
    IOSleep(3);
    for (unsigned i = 0; i < 2; ++i) IOLog("fuxi audio pins: reset gpio%u ctl %#x io %#x (released)\n", kResetPins[i], rd32(reset[i], 0), rd32(reset[i], 4));
    for (unsigned i = 0; i < gAudio.pinCount; ++i) if (i >= 4 && i < 6)
        IOLog("fuxi audio pins: i2c gpio%u ctl %#x io %#x (set)\n", kI2cPins[i - 4], rd32(gAudio.pins[i].va, 0), rd32(gAudio.pins[i].va, 4));
    return true;
}

bool setupClocks() {
    if (!mapRegion(kGcc, 0x1000, gAudio.gccLow) || !mapRegion(kGcc + 0x18000, 0x1000, gAudio.gcc18) ||
        !mapRegion(kGcc + 0x1e000, 0x1000, gAudio.gcc1e) || !mapRegion(kGcc + 0x23000, 0x1000, gAudio.gcc23) ||
        !mapRegion(kGcc + 0x52000, 0x1000, gAudio.gccVote)) return false;
    if (!sm8550_gcc_update32(reinterpret_cast<volatile uint32_t *>(gAudio.gccVote.va + (TB_GCC_GPLL0_ENABLE & 0xfff)), 0, 1u)) return false;
    for (unsigned i = 0; i < 10000 && !(rd32(gAudio.gccLow.va, TB_GCC_GPLL0_MODE) & (1u << 31)); ++i) IODelay(10);
    if (!sm8550_gcc_update32(reinterpret_cast<volatile uint32_t *>(gAudio.gccVote.va + (kVote1 & 0xfff)), 0, kVote1Bits)) return false;
    if (!sm8550_gcc_update32(reinterpret_cast<volatile uint32_t *>(gAudio.gccVote.va + (kVote2 & 0xfff)), 0, kVote2Bits)) return false;
    auto halt = [](uint32_t reg) -> uint32_t {
        const uintptr_t page = (reg >> 12) == 0x18 ? gAudio.gcc18.va : (reg >> 12) == 0x1e ? gAudio.gcc1e.va : gAudio.gcc23.va;
        return rd32(page, reg & 0xfff);
    };
    bool ok = false;
    for (unsigned i = 0; i < 2000 && !ok; ++i) {
        ok = true;
        for (uint32_t reg : kHalts) {const uint32_t v = halt(reg); if ((v & TB_CBCR_CLK_OFF) && !(v & 2u)) ok = false;}
        if (!ok) IODelay(10);
    }
    return ok;   // never touch an engine without running clocks
}

// Brings one engine to I2C at 400 kHz if the boot loader left it unconfigured, then hands it to the transfer core.
bool setupBus(unsigned b) {
    if (!mapRegion(kSe[b], TB_SE_SIZE, gAudio.se[b])) return false;
    const uintptr_t se = gAudio.se[b].va;
    const uintptr_t rcg = (b == 0 ? gAudio.gcc18.va : gAudio.gcc1e.va) + (kRcg[b] & 0xfff);
    unsigned level = 0xff;
    for (unsigned l = 0; l < TB_DFS_LEVELS && level == 0xff; ++l) {
        const uint64_t hz = tb_dfs_level_hz(rd32(rcg, TB_RCG_PERF_CFG(l)), rd32(rcg, TB_RCG_PERF_M(l)), rd32(rcg, TB_RCG_PERF_N(l)));
        if (hz == 19200000ULL) level = l;
    }
    const uint32_t proto = (rd32(se, GENI_FW_REVISION) >> 8) & 0xff;
    native_audio_stats[10 + b] = (int32_t)(proto << 24 | (rd32(se, GENI_CLK_CFG) & 0xffffff));
    if (proto != GENI_PROTO_I2C) return false;
    if (!(rd32(se, GENI_CLK_CFG) & 1u) || !rd32(se, GENI_SCL_COUNTERS)) {
        if (level == 0xff) return false;
        wr32(se, 0x28, rd32(se, 0x28) | 0x7fu);             // clock gating controls on
        wr32(se, 0xe30, rd32(se, 0xe30) | 0xfu);            // DMA clock gating controls on
        wr32(se, 0x24, 0x7fu);                              // default output control
        wr32(se, 0x20, 1u);                                 // force default
        wr32(se, 0xe18, 0);                                 // no GSI events
        wr32(se, 0x7c, level);
        wr32(se, GENI_CLK_CFG, kClkCfg);
        wr32(se, GENI_SCL_COUNTERS, kSclCounters);
    }
    const GeniIo io = {ioRd, ioWr, reinterpret_cast<void *>(se)};
    uint32_t config = 0;
    if (geni_i2c_prepare(&gAudio.bus[b], &io, 0x40, &config)) return false;
    native_audio_stats[10 + b] = (int32_t)config;
    return true;
}

bool setupAmps() {
    Cs35Step steps[CS35_MAX_STEPS];
    Cs35Run run;
    int32_t found = 0;
    for (unsigned amp = 0; amp < CS35_AMPS; ++amp) {
        const unsigned n = cs35_init_program(steps, cs35_slot(amp));
        if (!runProgram(amp, steps, n, run)) continue;
        native_audio_amps[amp][0] = run.reads[0];
        native_audio_amps[amp][1] = run.reads[1];
        found |= 1 << amp;
    }
    native_audio_stats[6] = found;
    return found != 0;
}

void readAmpStatus() {
    Cs35Step steps[CS35_MAX_STEPS];
    Cs35Run run;
    int32_t locked = 0, errors = 0;
    for (unsigned amp = 0; amp < CS35_AMPS; ++amp) {
        if (!(native_audio_stats[6] & (1 << amp))) continue;
        const unsigned n = cs35_status_program(steps);
        if (!runProgram(amp, steps, n, run)) continue;
        native_audio_amps[amp][2] = run.reads[0];
        native_audio_amps[amp][3] = run.reads[1];
        if (run.reads[1] & CS35_EINT2_PLL_LOCK) locked |= 1 << amp;
        if (run.reads[0] & CS35_EINT1_ERRORS) errors |= 1 << amp;
    }
    native_audio_stats[7] = locked;
    native_audio_stats[8] = errors;
}

void powerDownAmps() {
    Cs35Step steps[CS35_MAX_STEPS];
    Cs35Run run;
    for (unsigned amp = 0; amp < CS35_AMPS; ++amp) {
        if (!(native_audio_stats[6] & (1 << amp))) continue;
        runProgram(amp, steps, cs35_power_down_program(steps), run);
    }
}

bool waitUp(uint32_t ms) {
    const uint64_t end = nowMs() + ms;
    while (!__atomic_load_n(&gAudio.up, __ATOMIC_ACQUIRE)) {
        if (nowMs() >= end) return false;
        IOSleep(10);
    }
    return true;
}

// Asks until the framework manager says ready (status 1), 100 ms apart, at most 100 times.
bool dspReady() {
    uint8_t b[GPR_MAX_PACKET];
    for (unsigned query = 0; query < 100; ++query) {
        const GprPacket q = {.dst_domain = GPR_DOMAIN_ADSP, .src_domain = GPR_DOMAIN_APPS, .src_port = kPort, .dst_port = GPR_PORT_APM,
                             .token = ++gAudio.token, .opcode = GPR_OP_APM_GET_SPF_STATE};
        if (send(b, gpr_encode(b, sizeof b, &q, nullptr, 0))) {
            const uint64_t end = nowMs() + 1000;
            ArAnswer a;
            while (nowMs() < end && nextAnswer(a, 1000)) {
                if (a.opcode == GPR_OP_APM_SPF_STATE) {native_audio_stats[1] = (int32_t)a.status; if (a.status == 1) return true; break;}
                if (a.opcode == GPR_OP_BASIC_RESULT && a.result_opcode == GPR_OP_APM_GET_SPF_STATE) {native_audio_stats[1] = (int32_t)a.status; break;}
            }
        }
        IOSleep(100);
    }
    fail(51);
    return false;
}

bool setupShared() {
    const IOOptionBits shared = static_cast<IOOptionBits>(kIODirectionInOut) | static_cast<IOOptionBits>(kIOMemoryKernelUserShared);
    gAudio.control = OSSharedPtr<IOBufferMemoryDescriptor>(IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, shared, 4096, 4096), OSNoRetain);
    gAudio.outRing = OSSharedPtr<IOBufferMemoryDescriptor>(IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, shared,
        kRingFrames * SHENG_AUDIO_OUT_CHANNELS * 2, 4096), OSNoRetain);
    gAudio.inRing = OSSharedPtr<IOBufferMemoryDescriptor>(IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, shared,
        kRingFrames * SHENG_AUDIO_IN_CHANNELS * 2, 4096), OSNoRetain);
    if (!gAudio.control || !gAudio.outRing || !gAudio.inRing) return false;
    gAudio.ctl = static_cast<ShengAudioControl *>(gAudio.control->getBytesNoCopy());
    gAudio.out = static_cast<int16_t *>(gAudio.outRing->getBytesNoCopy());
    gAudio.in = static_cast<int16_t *>(gAudio.inRing->getBytesNoCopy());
    memset(gAudio.ctl, 0, 4096);
    memset(gAudio.out, 0, kRingFrames * SHENG_AUDIO_OUT_CHANNELS * 2);
    memset(gAudio.inRing->getBytesNoCopy(), 0, kRingFrames * SHENG_AUDIO_IN_CHANNELS * 2);
    mach_timebase_info_data_t tb;
    clock_timebase_info(&tb);
    ShengAudioControl *c = gAudio.ctl;
    c->rate = kRate; c->out_channels = SHENG_AUDIO_OUT_CHANNELS; c->in_channels = SHENG_AUDIO_IN_CHANNELS;
    c->period_frames = kPeriodFrames; c->ring_frames = kRingFrames; c->lead_frames = kLeadFrames;
    // 128-bit: with the 19.2 MHz timer (timebase 625/12) 1e9 * 12 << 32 overflows 64 bits, which made the shared timeline run 3.5 times
    // too fast for the plug-in and the audio server (113.7 ticks per frame instead of 400): choppy playback and capture until i535.
    c->ticks_per_frame_q32 = (uint64_t)(((__uint128_t)1000000000ULL * tb.denom << 32) / ((uint64_t)kRate * tb.numer));
    c->out_anchor_host = mach_absolute_time();
    c->in_anchor_host = c->out_anchor_host;
    c->version = SHENG_AUDIO_VERSION;
    __atomic_store_n(&c->magic, SHENG_AUDIO_MAGIC, __ATOMIC_RELEASE);
    return true;
}

// [audio-service] peak=: the largest sample magnitude the plug-in's playback (low half) and capture (high half) carried; the boot's test
// tone is not counted. gWinOutPeak / gWinInPeak track per-log-window peaks for live diagnostics.
extern "C" volatile int32_t native_audio_service[10];
volatile uint32_t gWinOutPeak, gWinInPeak;
void notePeak(const int16_t *p, uint32_t count, unsigned shift) {
    int32_t peak = 0;
    for (uint32_t i = 0; i < count; ++i) {const int32_t v = p[i] < 0 ? -p[i] : p[i]; if (v > peak) peak = v;}
    if (peak > 0x7fff) peak = 0x7fff;
    const uint32_t now = (uint32_t)native_audio_service[7], mine = (now >> shift) & 0xffffu;
    if ((uint32_t)peak > mine) native_audio_service[7] = (int32_t)((now & ~(0xffffu << shift)) | (uint32_t)peak << shift);
    volatile uint32_t *win = shift ? &gWinInPeak : &gWinOutPeak;
    if ((uint32_t)peak > __atomic_load_n(win, __ATOMIC_RELAXED)) __atomic_store_n(win, (uint32_t)peak, __ATOMIC_RELAXED);
}

// The frame of the shared timeline that plays now.
uint64_t framesNow() {
    const uint64_t now = mach_absolute_time(), anchor = gAudio.ctl->out_anchor_host;
    return now > anchor ? (uint64_t)(((__uint128_t)(now - anchor) << 32) / gAudio.ctl->ticks_per_frame_q32) : 0;
}

// [audio-sync]: playback resyncs, the least and most drift of playback from its steady lead (frames), capture resyncs.
extern "C" {volatile int32_t native_audio_sync[5] = {0, 0x7fffffff, -0x7fffffff, 0, 0};}
// The DSP answers a buffer once it has copied it into its own queue, so the steady distance between the next period and the play position
// is whatever the run settles at (i534: 200 to 870 frames, not kInFlight periods). Each run takes it once the queue has filled; when the
// DSP's clock and the host's have drifted three periods from it, the next period is set back to it (one click).
constexpr int64_t kDriftLimit = 3 * kPeriodFrames;
int64_t gBaseLead, gBaseCapture;
void syncPlayback() {
    const uint64_t now = framesNow(), played = gAudio.done - gAudio.first;
    const int64_t lead = (int64_t)(gAudio.next * kPeriodFrames) - (int64_t)now;
    if (played < 2 * kInFlight) return;
    if (played == 2 * kInFlight) {
        // The DSP takes buffers into a queue of its own before it answers, so a period is taken about gBaseLead before it plays. The
        // audio server must have written it by then: the published lead (the plug-in's latency and safety offset follow it) is that
        // plus two periods (i537: with a fixed 3360-frame safety offset 2233 periods were taken before they were written).
        gBaseLead = lead;
        native_audio_sync[4] = (int32_t)lead;
        const int64_t want = lead + 2 * (int64_t)kPeriodFrames;
        gAudio.ctl->lead_frames = (uint32_t)(want < (int64_t)kLeadFrames ? kLeadFrames : want > 24000 ? 24000 : want);
        return;
    }
    const int64_t drift = lead - gBaseLead;
    if (drift < native_audio_sync[1]) native_audio_sync[1] = (int32_t)drift;
    if (drift > native_audio_sync[2]) native_audio_sync[2] = (int32_t)drift;
    if (drift > kDriftLimit || drift < -kDriftLimit) {
        gAudio.next = (uint64_t)((int64_t)now + gBaseLead + kPeriodFrames / 2) / kPeriodFrames;
        native_audio_sync[0] = native_audio_sync[0] + 1;
    }
}
// The same for capture: the distance between the capture position and the play position settles once per run; capPos follows when it
// drifts three periods from that.
void syncCapture() {
    const int64_t gap = (int64_t)framesNow() - (int64_t)gAudio.capPos;
    if (gAudio.capDone < 2 * kInFlight) return;
    if (gAudio.capDone == 2 * kInFlight) {gBaseCapture = gap; return;}
    if (gap - gBaseCapture > kDriftLimit || gBaseCapture - gap > kDriftLimit) {
        gAudio.capPos = (uint64_t)((int64_t)gAudio.capPos + gap - gBaseCapture);
        native_audio_sync[3] = native_audio_sync[3] + 1;
    }
}

// Sends period n (timeline frames n * kPeriodFrames on) from the playback ring through DSP slot n % kSlots. The ring is not a multiple
// of the period, so a period can wrap; outside the test tone the frames taken are cleared, so a frame the plug-in did not write in time
// plays as silence instead of what the ring held one turn earlier (i531: periods past the ring's end read beyond it).
bool submit(uint64_t n) {
    uint8_t b[GPR_MAX_PACKET];
    const uint32_t slot = (uint32_t)(n % kSlots);
    volatile uint8_t *dst = gAudio.bufferVa + slot * kPeriodBytes;
    int16_t period[kPeriodFrames * kChannels];
    const uint32_t at = (uint32_t)((n * kPeriodFrames) % kRingFrames), head = kRingFrames - at < kPeriodFrames ? kRingFrames - at : kPeriodFrames;
    memcpy(period, gAudio.out + at * kChannels, head * kChannels * 2);
    if (head < kPeriodFrames) memcpy(period + head * kChannels, gAudio.out, (kPeriodFrames - head) * kChannels * 2);
    if (!gAudio.tone) {
        memset(gAudio.out + at * kChannels, 0, head * kChannels * 2);
        if (head < kPeriodFrames) memset(gAudio.out, 0, (kPeriodFrames - head) * kChannels * 2);
        // Late: the audio server is running and had not written the period yet (the five seconds kept after a stop do not count).
        uint64_t recent = 0;
        nanoseconds_to_absolutetime(100000000ULL, &recent);
        if ((gAudio.want & ShengAudioOutputRunning) && mach_absolute_time() - gAudio.ctl->out_written_host < recent &&
            gAudio.ctl->out_written < (n + 1) * kPeriodFrames) {
            gAudio.ctl->out_late = gAudio.ctl->out_late + 1;
        }
        // A hole: a period the plug-in had written past that still holds 64 silent frames in a row while sound was playing.
        else if ((gAudio.want & ShengAudioOutputRunning) && gAudio.ctl->out_written >= (n + 1) * kPeriodFrames) {
            uint32_t run = 0, longest = 0, loud = 0;
            for (uint32_t i = 0; i < kPeriodFrames; ++i) {
                const bool quiet = period[2 * i] == 0 && period[2 * i + 1] == 0;
                run = quiet ? run + 1 : 0;
                if (run > longest) longest = run;
                if (!quiet) loud++;
            }
            if (longest >= 64 && loud) gAudio.ctl->out_holes = gAudio.ctl->out_holes + 1;
        }
        notePeak(period, kPeriodFrames * kChannels, 0);
    }
    copyToDevice(dst, period, kPeriodBytes);
    cacheClean(const_cast<const uint8_t *>(gAudio.bufferVa + slot * kPeriodBytes), kPeriodBytes);
    if (!send(b, ar_write(b, sizeof b, kPort, (uint32_t)n, gAudio.dspAddr + slot * kPeriodBytes, gAudio.handle, kPeriodBytes))) return false;
    native_audio_stats[4] = native_audio_stats[4] + 1;
    gAudio.inFlight++;
    return true;
}

bool graphs(uint32_t opcode) {
    uint8_t b[GPR_MAX_PACKET];
    const uint32_t first = opcode == AR_OP_GRAPH_STOP ? AR_SG_PLAY : AR_SG_SPEAKER, second = first == AR_SG_PLAY ? AR_SG_SPEAKER : AR_SG_PLAY;
    const bool a = command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, opcode, first), b, opcode);
    const bool c = command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, opcode, second), b, opcode);
    return a && c;
}

void powerUpAmps() {
    Cs35Step steps[CS35_MAX_STEPS];
    Cs35Run run;
    for (unsigned amp = 0; amp < CS35_AMPS; ++amp)
        if (native_audio_stats[6] & (1 << amp)) runProgram(amp, steps, cs35_power_up_program(steps), run);
}

void startOutput() {
    if (gAudio.running) return;
    powerUpAmps();
    if (!graphs(AR_OP_GRAPH_PREPARE) || !graphs(AR_OP_GRAPH_START)) {powerDownAmps(); return;}
    // The DSP plays the first period at once, so it is the period of the timeline that plays now; the ones queued behind it follow in
    // order. (i533 labelled it kLeadFrames later, so every period was taken before the audio server wrote it: gaps, stutter and pops.)
    ShengAudioControl *c = gAudio.ctl;
    // The ring is cleared on init, after each consumed period in submit(), and in stopOutput(),
    // so do not wipe gAudio.out here (clearing on start raced with audiomxd writing short UI clicks).
    gAudio.next = gAudio.done = gAudio.first = (framesNow() + kPeriodFrames - 1) / kPeriodFrames;
    c->out_frames = 0;
    gAudio.inFlight = 0;
    gAudio.statusRead = false;
    gAudio.running = true;
    while (gAudio.inFlight < kInFlight && submit(gAudio.next)) gAudio.next++;
    __atomic_or_fetch(&c->state, ShengAudioOutputRunning, __ATOMIC_ACQ_REL);
    native_audio_stats[14] = native_audio_stats[14] + 1;
}

void stopOutput() {
    if (!gAudio.running) return;
    gAudio.running = false;
    graphs(AR_OP_GRAPH_STOP);
    powerDownAmps();
    if (!gAudio.tone) memset(gAudio.out, 0, kRingFrames * kChannels * 2);
    __atomic_and_fetch(&gAudio.ctl->state, ~ShengAudioOutputRunning, __ATOMIC_ACQ_REL);
    native_audio_stats[14] = native_audio_stats[14] + (1 << 16);
}

extern "C" {extern volatile int32_t native_mic_capture[8];}
// Asks the DSP to fill capture period n.
bool askCapture(uint64_t n) {
    uint8_t b[GPR_MAX_PACKET];
    const uint32_t slot = (uint32_t)(n % kCapSlots);
    if (!send(b, ar_read(b, sizeof b, kPort, (uint32_t)n, gAudio.dspAddr + kCapOffset + slot * kCapBytes, gAudio.handle, kCapBytes))) return false;
    gAudio.capInFlight++;
    return true;
}

void startInput() {
    if (gAudio.capturing || !gAudio.micReady) return;
    uint8_t b[GPR_MAX_PACKET];
    for (uint32_t sg : kMicUp) command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_PREPARE, sg), b, AR_OP_GRAPH_PREPARE);
    for (uint32_t sg : kMicUp)
        if (!command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_START, sg), b, AR_OP_GRAPH_START)) return;
    ShengAudioControl *c = gAudio.ctl;
    gAudio.capPos = framesNow();
    c->in_written = gAudio.capPos;
    c->in_frames = 0;
    memset(gAudio.in, 0, kRingFrames * 2);
    gAudio.capNext = gAudio.capDone = 0;
    gAudio.capInFlight = 0;
    gAudio.capturing = true;
    while (gAudio.capInFlight < kInFlight && askCapture(gAudio.capNext)) gAudio.capNext++;
    __atomic_or_fetch(&c->state, ShengAudioInputRunning, __ATOMIC_ACQ_REL);
    native_audio_stats[14] = native_audio_stats[14] + (1 << 8);
}

void stopInput() {
    if (!gAudio.capturing) return;
    gAudio.capturing = false;
    uint8_t b[GPR_MAX_PACKET];
    for (uint32_t sg : kMicDown) command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_STOP, sg), b, AR_OP_GRAPH_STOP);
    __atomic_and_fetch(&gAudio.ctl->state, ~ShengAudioInputRunning, __ATOMIC_ACQ_REL);
    native_audio_stats[14] = native_audio_stats[14] + (1 << 24);
}

// A returned capture buffer goes to the capture ring at the capture position. The DSP fills a buffer with whole frames of its own and may
// return fewer bytes than asked, from an offset into the buffer (i514: 956.6 bytes on average for 960); only those samples are taken, and
// the position advances by them. Copying whole periods put a few stale samples into every short one: the clicks of the recordings.
void captured(const ArAnswer &a) {
    if (gAudio.capInFlight) gAudio.capInFlight--;
    const uint32_t slot = (uint32_t)((a.address - (gAudio.dspAddr + kCapOffset)) / kCapBytes) % kCapSlots;
    const uint32_t offset = a.offset < kCapBytes ? a.offset & ~1u : 0, bytes = a.data_bytes < kCapBytes - offset ? a.data_bytes : kCapBytes - offset;
    const volatile int16_t *src = reinterpret_cast<const volatile int16_t *>(gAudio.bufferVa + kCapOffset + slot * kCapBytes + offset);
    const uint32_t count = bytes / 2;
    syncCapture();
    const uint64_t t = gAudio.capPos;
    int16_t capTmp[kPeriodFrames];
    const uint32_t take = count < kPeriodFrames ? count : kPeriodFrames;
    for (uint32_t i = 0; i < take; ++i) {
        const int16_t s = src[i];
        capTmp[i] = s;
        gAudio.in[(t + i) % kRingFrames] = s;
    }
    if (take) notePeak(capTmp, take, 16);
    gAudio.capPos = t + take;
    gAudio.ctl->in_written = gAudio.capPos;
    if (count < kPeriodFrames) native_audio_sync[3] = native_audio_sync[3] + (1 << 16);
    gAudio.capDone++;
    gAudio.ctl->in_frames = gAudio.ctl->in_frames + count;
    native_mic_capture[3] = native_mic_capture[3] + 1;
    if (gAudio.capturing) while (gAudio.capInFlight < kInFlight && askCapture(gAudio.capNext)) gAudio.capNext++;
}

void handle(const ArAnswer &a) {
    if (a.opcode == AR_OP_WRITE_DONE) {
        native_audio_stats[5] = native_audio_stats[5] + 1;
        if (a.status) native_audio_stats[1] = (int32_t)a.status;
        if (gAudio.inFlight) gAudio.inFlight--;
        gAudio.done++;
        gAudio.ctl->out_frames = (gAudio.done - gAudio.first) * kPeriodFrames;
        if (gAudio.running) {
            if (!gAudio.tone) syncPlayback();
            while (gAudio.inFlight < kInFlight && submit(gAudio.next)) gAudio.next++;
        }
        if (gAudio.running && !gAudio.statusRead && gAudio.done - gAudio.first == 10) {readAmpStatus(); gAudio.statusRead = true;}
    } else if (a.opcode == AR_OP_READ_DONE) {
        captured(a);
    } else if (a.opcode == GPR_OP_BASIC_RESULT && a.status) {
        native_audio_stats[1] = (int32_t)a.status;
    }
}

// Serves requests and answers until the end of time; with ms > 0 it returns after ms (the test tone).
void serve(uint32_t ms) {
    const uint64_t end = ms ? nowMs() + ms : 0;
    for (;;) {
        const uint32_t seenReq = __atomic_load_n(&gAudio.reqSeq, __ATOMIC_ACQUIRE);
        const uint32_t want = __atomic_load_n(&gAudio.want, __ATOMIC_ACQUIRE);
        if (!ms) {
            // The path stays up kKeepMs after the plug-in stops: the amplifiers' power-up would cut the start of the next sound.
            if (want & ShengAudioOutputRunning) {gAudio.stopAsked = 0; if (!gAudio.running) startOutput();}
            else if (gAudio.running && !gAudio.stopAsked) gAudio.stopAsked = nowMs();
            else if (gAudio.running && nowMs() - gAudio.stopAsked >= kKeepMs) {gAudio.stopAsked = 0; stopOutput();}
            if ((want & ShengAudioInputRunning) && !gAudio.capturing) startInput();
            if (!(want & ShengAudioInputRunning) && gAudio.capturing) stopInput();
        }
        ArAnswer a;
        if (nextAnswer(a, gAudio.running || gAudio.capturing ? 100 : 1000, ms ? nullptr : &seenReq)) handle(a);
        if (end && nowMs() >= end) return;
    }
}

void playTone() {
    const unsigned shift = gAudio.atten / 6 > 15 ? 15 : gAudio.atten / 6;
    for (uint32_t i = 0; i < kRingFrames; ++i) gAudio.out[2 * i] = gAudio.out[2 * i + 1] = (int16_t)(kSine[i % 64] >> shift);
    gAudio.tone = true;
    startOutput();
    serve(gAudio.toneMs);
    // Silence through the DSP's queue before the amplifiers power down, so the tone does not end in a click.
    memset(gAudio.out, 0, kRingFrames * kChannels * 2);
    serve(80);
    stopOutput();
    gAudio.tone = false;
    memset(gAudio.out, 0, kRingFrames * kChannels * 2);
    native_audio_service[7] = 0;
    stage(57);
}

// sheng-audio bit 8: an unattended check of the iOS output path. At 150 s of uptime one synthetic power button press locks the screen,
// and SpringBoard plays its lock sound through the audio server, the plug-in and this service; [audio-service] then counts the requests.
extern "C" bool sheng_buttons_press(uint32_t mask, uint32_t ms);
void lockSoundThread(void *, wait_result_t) {
    uint64_t up = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &up);
    const uint64_t at = 150ull * 1000000000ull;
    if (up < at) IOSleep((uint32_t)((at - up) / 1000000ull));
    native_audio_service[6] = sheng_buttons_press(1u << 1, 150) ? 1 : -1;
}

bool openGraphs() {
    uint8_t b[GPR_MAX_PACKET];
    const ArFormat f = {kRate, 16, kChannels};
    if (!command(ar_open_speaker_device(b, sizeof b, kPort, ++gAudio.token), b, AR_OP_GRAPH_OPEN)) {fail(54); return false;}
    if (!command(ar_config_speaker_device(b, sizeof b, kPort, ++gAudio.token, &f), b, AR_OP_SET_CFG)) {fail(55); return false;}
    if (!command(ar_open_playback_stream(b, sizeof b, kPort, ++gAudio.token), b, AR_OP_GRAPH_OPEN)) {fail(56); return false;}
    if (!command(ar_config_playback_stream(b, sizeof b, kPort, ++gAudio.token, &f), b, AR_OP_SET_CFG)) {fail(57); return false;}
    if (!command(ar_config_playback_shmem(b, sizeof b, kPort, ++gAudio.token, &f), b, AR_OP_SET_CFG)) {fail(58); return false;}
    if (!command(ar_map(b, sizeof b, kPort, ++gAudio.token, gAudio.dspAddr, kBufferBytes), b, AR_OP_MEM_MAP)) {fail(53); return false;}
    return true;
}

// ---- the microphones (sheng-audio bit 2) ----
// The codec (WCD938x) sits on the TX SoundWire master of the low power audio subsystem. Every LPASS register below (pins, VA and TX
// macros, SoundWire) is unclocked until the DSP's PRM grants the macro and digital codec votes: they are touched only after those succeed.
constexpr uint64_t kLpassTlmm = 0x06e80000ULL, kLpassSlew = 0x07250000ULL + 0xa000, kTxMacro = 0x06ae0000ULL, kVaMacro = 0x06d44000ULL,
    kSwrTx = 0x06d30000ULL;
constexpr unsigned kWcdResetPin = 108;
void micStage(int s) {native_mic_stats[0] = s;}
void micFail(int s) {native_mic_stats[0] = -s;}

// The codec's 1.8 V rail (vreg_l15b_1p8) through active TCS 2 of the apps RSC (0: the WiFi bring-up, 1: the DSP's proxy votes).
bool micRail() {
    // A copy of the command database, held only while the rail is voted (a static copy would sit in the kernel's __DATA).
    constexpr size_t kDbSize = 0x20000;
    struct CmdDbCopy {uint8_t *bytes = static_cast<uint8_t *>(IOMallocData(kDbSize)); ~CmdDbCopy() {if (bytes) IOFreeData(bytes, kDbSize);}} copy;
    uint8_t *const db = copy.bytes;
    if (!db) return false;
    Region dbw, rsc;
    if (!mapRegion(0x81c60000ULL, kDbSize, dbw)) return false;
    for (size_t i = 0; i < kDbSize; i += 4) {const uint32_t w = rd32(dbw.va, (uint32_t)i); memcpy(db + i, &w, 4);}
    QcomRpmhResource res;
    if (qcom_cmd_db_find(db, kDbSize, "ldob15", &res)) return false;
    native_mic_stats[2] = 1;
    if (!mapRegion(0x17a20000ULL, 0x10000, rsc)) return false;
    const QcomRscLayout layout = qcom_rsc_layout(rd32(rsc.va, 0));
    AppsSmmuLock tcsOwner;   // TCS 2 is shared with USB, touch, and cpufreq mem-bcm
    auto send = [&](uint32_t address, uint32_t value) {
        QcomRpmhWrite writes[16];
        const unsigned n = qcom_rpmh_active_request(&layout, 2, &address, &value, 1, writes, 16);
        for (unsigned i = 0; i < n; ++i) wr32(rsc.va, 0xd00 + writes[i].offset, writes[i].value);
        IOSleep(2);
        const unsigned m = qcom_rpmh_finish(&layout, 2, writes, 16);
        for (unsigned i = 0; i < m; ++i) wr32(rsc.va, 0xd00 + writes[i].offset, writes[i].value);
    };
    send(res.address + 8, 7);       // high power mode
    send(res.address, 1800);
    send(res.address + 4, 1);
    native_mic_stats[2] = 3;
    // Xiaomi 13 (fuxi) DTBO routes BOB1 (bobb1, 3.30..3.96 V) to wcd938x-codec:cdc-vdd-mic-bias-supply.
    // Without bobb1 enabled, WCD9385 MICBIAS1..4 have no input supply and ADC capture only returns noise floor.
    QcomRpmhResource bob;
    if (!qcom_cmd_db_find(db, kDbSize, "bobb1", &bob)) {
        send(bob.address + 8, 6);   // PMIC5_BOB_MODE_AUTO = 6 (PASS=2, PFM=4, AUTO=6, PWM=7)
        send(bob.address, 3300);    // 3.30 V
        send(bob.address + 4, 1);   // enable
        native_mic_stats[2] = 7;
    }
    return true;
}

// fuxi r342: one camera rail per call (voltage, mode, enable in one TCS request), as scyx2611/fuxi-ios fuxi_camera.c does.
// The r33x fuxi_cam_vrm_enable() voted 12 rails at once with guessed voltages and reset the phone; the camera probe now
// powers one sensor at a time with that driver's tables. Returns 0, or 1 = rail missing from cmd-db, 2 = map failed.
extern "C" int fuxi_cam_rail(const char *name, uint32_t mv, uint32_t mode, int on) {
    constexpr size_t kDbSize = 0x20000;
    struct CmdDbCopy {uint8_t *bytes = static_cast<uint8_t *>(IOMallocData(kDbSize)); ~CmdDbCopy() {if (bytes) IOFreeData(bytes, kDbSize);}} copy;
    uint8_t *const db = copy.bytes;
    if (!db) return 2;
    Region cmdDb, rsc;
    if (!mapRegion(0x81c60000ULL, kDbSize, cmdDb) || !mapRegion(0x17a20000ULL, 0x10000, rsc)) return 2;
    for (size_t i = 0; i < kDbSize; i += 4) {const uint32_t w = rd32(cmdDb.va, (uint32_t)i); memcpy(db + i, &w, 4);}
    QcomRpmhResource r;
    if (qcom_cmd_db_find(db, kDbSize, name, &r)) return 1;
    const QcomRscLayout layout = qcom_rsc_layout(rd32(rsc.va, 0));
    uint32_t addresses[3], values[3];
    unsigned count = 0;
    if (on) {
        addresses[count] = r.address;     values[count++] = mv;
        addresses[count] = r.address + 8; values[count++] = mode;
        addresses[count] = r.address + 4; values[count++] = 1;
    } else {
        addresses[count] = r.address + 4; values[count++] = 0;
    }
    AppsSmmuLock tcsOwner;   // TCS 2 is shared with USB, touch, mic and cpufreq mem-bcm
    QcomRpmhWrite writes[16];
    const unsigned n = qcom_rpmh_active_request(&layout, 2, addresses, values, count, writes, 16);
    for (unsigned i = 0; i < n; ++i) wr32(rsc.va, 0xd00 + writes[i].offset, writes[i].value);
    IOSleep(2);
    const unsigned m = qcom_rpmh_finish(&layout, 2, writes, 16);
    for (unsigned i = 0; i < m; ++i) wr32(rsc.va, 0xd00 + writes[i].offset, writes[i].value);
    return 0;
}

// The PRM commands go out from the PRM's own port, as its client sends them (i504: from our port the first vote was refused with status 1).
// [1] the three results: status of the macro vote | digital codec vote << 8 | clock request << 16 (0xff: no answer).
bool micPrm() {
    uint8_t b[GPR_MAX_PACKET];
    uint32_t statuses = 0;
    auto run = [&](uint32_t n) {
        native_mic_stats[1] = -1;
        const bool done = command(n, b, AR_OP_PRM_REQUEST);
        return done ? 0u : native_mic_stats[1] == -1 ? 0xffu : ((uint32_t)native_mic_stats[1] & 0xffu ? (uint32_t)native_mic_stats[1] & 0xffu : 0xfeu);
    };
    statuses |= run(ar_prm_vote(b, sizeof b, AR_PRM_IID, ++gAudio.token, AR_HW_MACRO, 1));
    statuses |= run(ar_prm_vote(b, sizeof b, AR_PRM_IID, ++gAudio.token, AR_HW_DCODEC, 1)) << 8;
    // The TX core clock: 19.2 MHz "couple no" as the macro drivers ask, else 9.6 MHz, else attribute 0 (i505 refused the first with 1).
    // [1] bits 31:24 say which one the DSP took (1 to 3, 0 none).
    static const struct {uint32_t hz, attribute;} clocks[] = {{19200000, 1}, {9600000, 1}, {19200000, 0}};
    uint32_t taken = 0, clock = 0;
    for (unsigned i = 0; i < 3 && !taken; ++i) {
        clock = run(ar_prm_clock_attr(b, sizeof b, AR_PRM_IID, ++gAudio.token, AR_CLK_TX_CORE_MCLK, clocks[i].hz, clocks[i].attribute));
        if (!clock) taken = i + 1;
    }
    statuses |= clock << 16 | taken << 24;
    native_mic_stats[1] = (int32_t)statuses;
    return (statuses & 0xffffu) == 0;   // register access needs the two votes; the clock only drives the bus
}

// SoundWire command FIFO of the TX master (v2.0 layout).
struct Swr {Region r; uint8_t id;};
Swr gSwr;
uint32_t swrPack(uint8_t data, uint8_t dev, uint8_t id, uint16_t reg) {return reg | (uint32_t)id << 16 | (uint32_t)dev << 20 | (uint32_t)data << 24;}
uint8_t nextId() {gSwr.id = gSwr.id < 14 ? gSwr.id + 1 : 0; return gSwr.id;}
bool swrWrite(uint8_t dev, uint16_t reg, uint8_t value) {
    for (unsigned i = 0; i < 100 && ((rd32(gSwr.r.va, 0x5050) >> 8) & 0x1f) >= 8; ++i) IODelay(50);
    wr32(gSwr.r.va, 0x5020, swrPack(value, dev, nextId(), reg));
    return true;
}
bool swrRead(uint8_t dev, uint16_t reg, uint8_t *value) {
    const uint8_t id = nextId();
    wr32(gSwr.r.va, 0x5024, swrPack(1, dev, id, reg));
    for (unsigned i = 0; i < 200; ++i) {
        if ((rd32(gSwr.r.va, 0x5050) >> 16) & 0x1f) {
            const uint32_t v = rd32(gSwr.r.va, 0x5040);
            if (((v >> 8) & 0xf) == id) {*value = (uint8_t)v; return true;}
            wr32(gSwr.r.va, 0x308, 1);   // flush and give up on a stale answer
            break;
        }
        IODelay(50);
    }
    native_mic_stats[14] = native_mic_stats[14] + 1;
    return false;
}

// The capture stream of Xiaomi 13 (fuxi) bottom main microphone ("main-mic" / "handset-mic" in stock odm mixer_paths_kalama_mtp.xml:
// AMIC1 on MICBIAS1 2.75 V into ADC1, slave data port 1 channel 1, master port 2 channel 1, TX decimator 0 from SWR_MIC0, codec DMA TX3)
// for audio bit 2, run for about two seconds: [0] stage (positive progress, negative the failing step), [1] last DSP status,
// [2] periods asked, [3] periods returned, [4] bytes, [5] peak, [6] mean absolute value, [7] non-zero samples.
extern "C" {volatile int32_t native_mic_capture[8];}
bool swrUpdate(uint8_t dev, uint16_t reg, uint8_t mask, uint8_t value) {
    uint8_t v = 0;
    if (!swrRead(dev, reg, &v)) return false;
    return swrWrite(dev, reg, (uint8_t)((v & ~mask) | (value & mask)));
}
void capStage(int s) {native_mic_capture[0] = s;}
bool micStream(uint8_t dev, uintptr_t tx, uintptr_t m) {
    capStage(1);
    // Codec start (the codec driver's io_init), with the hardware's 1 ms and 10 ms waits.
    bool ok = swrUpdate(dev, 0x3103, 0x0e, 0x0e) && swrUpdate(dev, 0x3103, 0x80, 0x80);
    IOSleep(1);
    ok = ok && swrUpdate(dev, 0x3103, 0x40, 0x40);
    IOSleep(1);
    ok = ok && swrUpdate(dev, 0x312a, 0x10, 0) && swrUpdate(dev, 0x3029, 0xf0, 0x80) && swrUpdate(dev, 0x3001, 0x80, 0x80) &&
         swrUpdate(dev, 0x3001, 0x40, 0x40);
    IOSleep(10);
    ok = ok && swrUpdate(dev, 0x3001, 0x40, 0) && swrUpdate(dev, 0x345b, 0x02, 0x02) && swrUpdate(dev, 0x31e1, 0xff, 0x14) &&
         swrUpdate(dev, 0x31df, 0x1f, 0x08);
    static const uint8_t fb[5] = {0x55, 0x44, 0x11, 0, 0};
    for (unsigned i = 0; i < 5 && ok; ++i) ok = swrWrite(dev, (uint16_t)(0x34d0 + i), fb[i]);
    for (uint16_t r : (const uint16_t[]){0x306b, 0x306e, 0x3071, 0x3074}) ok = ok && swrUpdate(dev, r, 0xe0, 0xe0);
    ok = ok && swrUpdate(dev, 0x308f, 0x01, 0);
    if (!ok) {capStage(-1); return false;}
    capStage(2);
    // fuxi main-mic (AMIC1): MICBIAS1 (0x3022) at 2.75 V (0x23, matching DTB qcom,cdc-micbias1-mv = 2750), then enabled (0x40);
    // AMIC1 analog select (0x345a bit 0 = 1: Xiaomi 13 wcd938x_dlkm.ko default is 0x0f, 1=AMIC, 0=DMIC; mainline wcd938x.h has a typo defining AMIC=0);
    // TX analog & div2 clocks (0x3408); ADC1 request in normal mode (0x3457 FS_RATE_4P8, 0x300f bit 6 HPF1_INIT pulse,
    // 0x3410 bits 3:0 TXD0_MODE = 3, 0x3409 bit 4 TXD0_CLK_EN); ADC1 gain 16 (+24 dB) in ANA_TX_CH1 (0x300e).
    ok = swrUpdate(dev, 0x3022, 0x3f, 0x23) && swrUpdate(dev, 0x3409, 0xf0, 0xf0) && swrUpdate(dev, 0x3408, 0x10, 0x10) &&
         swrUpdate(dev, 0x3417, 0x01, 0x01) && swrUpdate(dev, 0x3022, 0xc0, 0x40) && swrUpdate(dev, 0x345a, 0x01, 0x01) &&
         swrUpdate(dev, 0x3408, 0x18, 0x18) && swrUpdate(dev, 0x3457, 0x03, 0x02) && swrUpdate(dev, 0x300f, 0x40, 0x40) &&
         swrUpdate(dev, 0x3410, 0x0f, 0x03) && swrUpdate(dev, 0x3409, 0x10, 0x10) && swrUpdate(dev, 0x300f, 0x40, 0) &&
         swrUpdate(dev, 0x300e, 0x1f, 16);
    if (!ok) {capStage(-2); return false;}
    capStage(3);
    // Slave data port 1 (ADC1/ADC2), channel 1 (BIT(0) = ADC1), both banks: isochronous normal mode, 1 bit per sample,
    // sample interval 2, offsets 0, horizontal start and stop 15, lane 2; then prepare and enable channel 1.
    for (uint16_t bank = 0; bank <= 0x10 && ok; bank += 0x10)
        ok = swrWrite(dev, (uint16_t)(0x122 + bank), 1) && swrWrite(dev, (uint16_t)(0x123 + bank), 0) && swrWrite(dev, (uint16_t)(0x124 + bank), 0) &&
             swrWrite(dev, (uint16_t)(0x125 + bank), 0) && swrWrite(dev, (uint16_t)(0x126 + bank), 0xff) && swrWrite(dev, (uint16_t)(0x128 + bank), 2);
    ok = ok && swrWrite(dev, 0x102, 0) && swrWrite(dev, 0x103, 0) && swrWrite(dev, 0x105, 0x01);
    for (uint16_t bank = 0; bank <= 0x10 && ok; bank += 0x10) ok = swrWrite(dev, (uint16_t)(0x120 + bank), 0x01);
    if (!ok) {capStage(-3); return false;}
    // Master data port 2 in both banks: sample interval 1 (bits 7:0), channel 1 enabled (EN_CHAN = BIT(0) << 24) in PORT_CTRL_BANK (0x1224),
    // lane 2 (0x02, matching Slave DP1 lane 2 and sm8550.dtsi qcom,ports-lane-control) in PORT_CTRL_2_BANK (0x1228), horizontal 0..15, word length 1.
    for (uint32_t bank = 0; bank < 2; ++bank) {
        wr32(m, 0x1224 + 0x40 * bank, 0x01u | 0x01u << 24);
        wr32(m, 0x1228 + 0x40 * bank, 0x02);
        wr32(m, 0x1234 + 0x40 * bank, 0xf0);
    }
    wr32(m, 0x122c, 0);
    capStage(4);
    // TX macro decimator 0: SWR_MIC0 (index 1, Master DP2 CH1) through SWR_MIC, 48 kHz, 150 Hz high-pass, clock on, muted until settling.
    wr32(tx, 0x100, (rd32(tx, 0x100) & ~0xfu) | 1);
    wr32(tx, 0x104, (rd32(tx, 0x104) & ~3u) | 1);
    wr32(tx, 0x404, (rd32(tx, 0x404) & ~(3u << 5 | 3u << 1)) | 2u << 5);
    wr32(tx, 0x400, (rd32(tx, 0x400) & ~0x3fu) | 4 | 0x10);
    wr32(tx, 0x400, rd32(tx, 0x400) | 0x20);
    capStage(5);
    // The DSP's capture graphs.
    uint8_t b[GPR_MAX_PACKET];
    const ArFormat f = {kRate, 16, 1};
    if (!command(ar_open_mic_device(b, sizeof b, kPort, ++gAudio.token), b, AR_OP_GRAPH_OPEN)) {capStage(-6); return false;}
    if (!command(ar_config_mic_device(b, sizeof b, kPort, ++gAudio.token, &f, 1), b, AR_OP_SET_CFG)) {capStage(-7); return false;}
    if (!command(ar_open_capture_stream(b, sizeof b, kPort, ++gAudio.token), b, AR_OP_GRAPH_OPEN)) {capStage(-8); return false;}
    if (!command(ar_config_capture_stream(b, sizeof b, kPort, ++gAudio.token, &f), b, AR_OP_SET_CFG)) {capStage(-9); return false;}
    for (uint32_t sg : kMicUp)
        if (!command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_PREPARE, sg), b, AR_OP_GRAPH_PREPARE)) {capStage(-10); return false;}
    for (uint32_t sg : kMicUp)
        if (!command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_START, sg), b, AR_OP_GRAPH_START)) {capStage(-11); return false;}
    capStage(6);
    IOSleep(300);
    wr32(tx, 0x400, rd32(tx, 0x400) & ~0x10u);   // unmute after the analog path's settling time
    // Read 200 periods (2 s) through four buffers in the second half of the DSP buffer.
    uint64_t sum = 0, samples = 0;
    int32_t peak = 0, nonzero = 0;
    uint32_t asked = 0, back = 0;
    auto ask = [&](uint32_t n) {
        const uint32_t slot = n % kCapSlots;
        if (send(b, ar_read(b, sizeof b, kPort, n, gAudio.dspAddr + kCapOffset + slot * kCapBytes, gAudio.handle, kCapBytes))) {++asked; native_mic_capture[2] = (int32_t)asked;}
    };
    for (uint32_t n = 0; n < 4; ++n) ask(n);
    while (back < 200) {
        ArAnswer a;
        if (!nextAnswer(a, 1000)) {capStage(-12); break;}
        if (a.opcode == AR_OP_READ_DONE) {
            native_mic_capture[1] = (int32_t)a.status;
            const uint32_t slot = (uint32_t)((a.address - (gAudio.dspAddr + kCapOffset)) / kCapBytes) % kCapSlots;
            const volatile int16_t *p = reinterpret_cast<const volatile int16_t *>(gAudio.bufferVa + kCapOffset + slot * kCapBytes);
            const uint32_t count = (a.data_bytes ? a.data_bytes : kCapBytes) / 2;
            for (uint32_t i = 0; i < count && i < kPeriodFrames; ++i) {
                const int32_t v = p[i] < 0 ? -p[i] : p[i];
                sum += (uint32_t)v; ++samples;
                if (v > peak) peak = v;
                if (v) ++nonzero;
            }
            native_mic_capture[3] = (int32_t)++back;
            native_mic_capture[4] = native_mic_capture[4] + (int32_t)a.data_bytes;
            native_mic_capture[5] = peak;
            native_mic_capture[6] = samples ? (int32_t)(sum / samples) : 0;
            native_mic_capture[7] = nonzero;
            if (asked < 200) ask(asked);
        } else if (a.opcode == GPR_OP_BASIC_RESULT && a.status) {
            native_mic_capture[1] = (int32_t)a.status;
        }
    }
    for (uint32_t sg : kMicDown) command(ar_graph_command(b, sizeof b, kPort, ++gAudio.token, AR_OP_GRAPH_STOP, sg), b, AR_OP_GRAPH_STOP);
    if (native_mic_capture[0] > 0) capStage(7);
    gAudio.micReady = native_mic_capture[0] == 7;
    return gAudio.micReady;
}

bool micBringUp() {
    const uint64_t t0 = nowMs();
    micStage(1);
    if (!micRail()) {micFail(1); return false;}
    // The codec out of reset (active low).
    Region reset;
    if (!mapRegion(kTlmm + tb_tlmm_ctl(kWcdResetPin), 0x1000, reset)) {micFail(2); return false;}
    wr32(reset.va, 4, 0);
    wr32(reset.va, 0, 1u << 9 | 7u << 6);   // GPIO, output, 16 mA
    IOSleep(20);
    wr32(reset.va, 4, 1u << 1);
    IOSleep(20);
    micStage(3);
    if (!micPrm()) {micFail(3); return false;}
    micStage(4);
    // TX SoundWire pins: clock gpio0, data gpio1/2/14 (function 1, 2 mA, data with bus hold), slew rate 1.
    Region lpi, slew;
    if (!mapRegion(kLpassTlmm, 0xf000, lpi) || !mapRegion(kLpassSlew & ~0xfffULL, 0x1000, slew)) {micFail(4); return false;}
    static const struct {unsigned pin, slew; uint32_t pull;} pins[] = {{0, 0, 0}, {1, 2, 2}, {2, 4, 2}, {14, 6, 2}};
    uint32_t sv = rd32(slew.va, (uint32_t)(kLpassSlew & 0xfff));
    for (auto &p : pins) {
        wr32(lpi.va, p.pin * 0x1000, 1u << 2 | p.pull);
        sv = (sv & ~(3u << p.slew)) | 1u << p.slew;
    }
    wr32(slew.va, (uint32_t)(kLpassSlew & 0xfff), sv);
    micStage(5);
    // VA macro frame sync generator (the TX macro's fsgen), then the TX macro MCLK and its SoundWire clock with a reset pulse.
    Region va, tx;
    if (!mapRegion(kVaMacro, 0x1000, va) || !mapRegion(kTxMacro, 0x1000, tx)) {micFail(5); return false;}
    wr32(va.va, 0x0, rd32(va.va, 0x0) | 1);
    wr32(va.va, 0x4, rd32(va.va, 0x4) | 3);
    wr32(va.va, 0x4, (rd32(va.va, 0x4) & ~2u) | 1);
    wr32(va.va, 0x80, rd32(va.va, 0x80) | 2);
    // On SM8550 the VA macro also gates the SoundWire master clock (its SWR control, reset pulse around the enable) and sets the mic
    // clock dividers to 1; i508 started the master with only the TX macro's gate and the master took no writes.
    for (uint32_t r = 0xd0; r <= 0xd8; r += 4) wr32(va.va, r, (rd32(va.va, r) & ~0xeeu) | 0xccu);
    wr32(va.va, 0x8, rd32(va.va, 0x8) | 2);
    wr32(va.va, 0x8, rd32(va.va, 0x8) | 1);
    wr32(va.va, 0x8, rd32(va.va, 0x8) & ~2u);
    wr32(tx.va, 0x90, rd32(tx.va, 0x90) | 1);
    wr32(tx.va, 0x0, rd32(tx.va, 0x0) | 1);
    wr32(tx.va, 0x4, rd32(tx.va, 0x4) | 1);
    wr32(tx.va, 0x8, rd32(tx.va, 0x8) | 2);
    wr32(tx.va, 0x8, rd32(tx.va, 0x8) | 1);
    wr32(tx.va, 0x8, rd32(tx.va, 0x8) & ~2u);
    native_mic_stats[10] = (int32_t)rd32(tx.va, 0x0);
    native_mic_stats[11] = (int32_t)rd32(va.va, 0x0);
    micStage(6);
    // The TX SoundWire master as the bus driver starts it: 50 rows x 16 columns, auto enumeration, no-ping limit, CPU execution
    // environment, clock start, 7 command retries, enable, pulse interrupts.
    if (!mapRegion(kSwrTx, 0x10000, gSwr.r)) {micFail(6); return false;}
    const uintptr_t m = gSwr.r.va;
    native_mic_stats[3] = (int32_t)rd32(m, 0x00);
    if ((rd32(m, 0x00) >> 24) != 2) {micFail(7); return false;}
    wr32(m, 0x008, 1);          // soft reset, as the bus driver does before it starts the master again
    IOSleep(1);
    wr32(m, 0x101c, 1u << 3 | 7u);
    wr32(m, 0x500, 1);
    wr32(m, 0x1048, (rd32(m, 0x1048) & ~(0x1fu << 17)) | 0x1fu << 17);
    wr32(m, 0x018, 1);
    wr32(m, 0x5060, 1);
    wr32(m, 0x314, 7u | 1u << 31);
    wr32(m, 0x004, 1);
    wr32(m, 0x004, 2);
    wr32(m, 0x5008, 0xffffffffu);
    wr32(m, 0x5004, 0x1ffff);
    wr32(m, 0x004, 3);
    for (unsigned i = 0; i < 500 && !(rd32(m, 0x5064) & 1); ++i) IOSleep(1);
    {
        const uint32_t txr[4] = {0x0, 0x4, 0x8, 0x90}, var[3] = {0x0, 0x8, 0x80}, mr[7] = {0x4, 0x18, 0x1044, 0x104c, 0x5060, 0x5064, 0x5000};
        unsigned k = 0;
        for (uint32_t r : txr) native_mic_regs[k++] = rd32(tx.va, r);
        for (uint32_t r : var) native_mic_regs[k++] = rd32(va.va, r);
        for (uint32_t r : mr) native_mic_regs[k++] = rd32(m, r);
        native_mic_regs[k++] = rd32(lpi.va, 0);
        native_mic_regs[k++] = rd32(slew.va, (uint32_t)(kLpassSlew & 0xfff));
    }
    native_mic_stats[4] = (int32_t)rd32(m, 0x5064);
    native_mic_stats[13] = (int32_t)rd32(m, 0x100);
    micStage(7);
    // The codec attaches and is enumerated (device number 1).
    uint32_t slaves = 0;
    for (unsigned i = 0; i < 200 && !((slaves = rd32(m, 0x1090)) & 0x3fffcu); ++i) IOSleep(5);
    native_mic_stats[5] = (int32_t)slaves;
    native_mic_stats[12] = (int32_t)rd32(m, 0x5000);
    native_mic_stats[6] = (int32_t)rd32(m, 0x530 + 8);
    native_mic_stats[7] = (int32_t)rd32(m, 0x534 + 8);
    if (!(slaves & 0x3fffcu)) {micFail(8); return false;}
    unsigned dev = 1;
    while (dev < 11 && ((slaves >> (2 * dev)) & 3) == 0) ++dev;
    micStage(8);
    uint8_t efuse = 0, id0 = 0, id1 = 0;
    if (swrRead((uint8_t)dev, 0x34b0, &efuse)) native_mic_stats[8] = efuse;
    if (swrRead((uint8_t)dev, 0x50, &id0) && swrRead((uint8_t)dev, 0x51, &id1)) native_mic_stats[9] = id0 | id1 << 8;   // SCP_DevId_0/1
    native_mic_stats[15] = (int32_t)(nowMs() - t0);
    micStage(9);
    micStream((uint8_t)dev, tx.va, m);
    return true;
}

bool publishService() {
    void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if (!handle) return false;
    native_audio_service_static_init();
    if (OSMetaClass::postModLoad(handle)) return false;
    sheng_audio_service_start();
    return true;
}

// fuxi: audiopd is a static PD that HLOS starts (Android: audioadsprpcd audiopd ->
// FastRPC INIT_CREATE_STATIC, method 8, in 3: {pid, namelen, pageslen}, name, pages).
// Until it runs, ADSP never opens adsp_apps. Arguments live in one 4 KiB low-DRAM page
// past the period buffer, mapped through the compute SMMU bypass streams (SID 5).
struct __attribute__((packed)) RpcMsg {uint32_t pid, tid; uint64_t ctx; uint32_t handle, sc; uint64_t addr, size;};
struct __attribute__((packed)) RpcRsp {uint64_t ctx; int32_t ret; uint32_t flags, version;};
constexpr uint64_t kRpcPa = 0xd0010000ULL, kRpcSid = 5;
constexpr uint16_t kRpcStreams[] = {0x1005, 0x1085, 0x1065};
volatile int32_t gRpcUp, gRpcRx, gRpcRet = 0x7fffffff;
ShengAdspChannel *gSharedRpcCh = nullptr;
void (*gSensorRpcRx)(void *, const uint8_t *, uint32_t) = nullptr;
void rpcState(void *, int up) {__atomic_store_n(&gRpcUp, up, __ATOMIC_RELEASE);}
void rpcReceive(void *ctx, const uint8_t *data, uint32_t length) {
    __atomic_fetch_add(&gRpcRx, 1, __ATOMIC_RELAXED);
    auto sfn = __atomic_load_n(&gSensorRpcRx, __ATOMIC_ACQUIRE);
    if (sfn) sfn(ctx, data, length);
    if (length >= sizeof(RpcRsp)) {
        RpcRsp r;
        memcpy(&r, data, sizeof r);
        if (r.ctx == 0x3a3) __atomic_store_n(&gRpcRet, r.ret, __ATOMIC_RELEASE);
        if (r.ctx == 0x3a3)   // fuxi r343: the channel also carries the sensors PD's traffic; log only the audio PD's answer
            IOLog("fuxi audio rpc: rx len %u ctx %#llx ret %#x flags %#x\n",
                  length, (unsigned long long)r.ctx, (unsigned)r.ret, r.flags);
    }
}
void startAudioPd() {
    static const ShengAdspClient client = {rpcState, rpcReceive};
    ShengAdspChannel *ch = nullptr;
    for (int i = 0; i < 900 && !ch; ++i) {
        ch = sheng_adsp_channel("fastrpcglink-apps-dsp", 2048, 24, 0, &client, nullptr);   // fuxi r356: 24 intents (the sensors PD shares it; the reference sensors glue used 24)
        if (!ch) IOSleep(100);
    }
    if (!ch) {IOLog("fuxi audio rpc: no fastrpc channel\n"); return;}
    for (int i = 0; i < 900 && !__atomic_load_n(&gRpcUp, __ATOMIC_ACQUIRE); ++i) IOSleep(100);
    const int32_t up = __atomic_load_n(&gRpcUp, __ATOMIC_ACQUIRE);
    IOLog("fuxi audio rpc: channel up %d\n", (int)up);
    if (!up) return;
    unsigned mask = 0;
    {
        AppsSmmuLock smmuLock;
        struct smmu_io io = {reinterpret_cast<void *>(gAudio.smmu.va), smmuRd, smmuWr};
        for (unsigned i = 0; i < sizeof kRpcStreams / sizeof *kRpcStreams; ++i) {
            struct smmu_plan plan = smmu_plan_bypass(&io, kRpcStreams[i], kRpcPa, 4096);
            if (!(plan.error ? plan.error : smmu_configure_bypass(&io, &plan, kRpcStreams[i]))) mask |= 1u << i;
        }
    }
    IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(kRpcPa, 4096, kIODirectionInOut);
    IOMemoryMap *map = md ? md->map(kIOMapWriteCombineCache) : nullptr;
    if (!map) {
        if (md) md->release();
        IOLog("fuxi audio rpc: no map\n");
        return;
    }
    volatile uint64_t *w = reinterpret_cast<volatile uint64_t *>(map->getVirtualAddress());
    for (unsigned i = 0; i < 512; ++i) w[i] = 0;
    const uint64_t base = kRpcPa | (kRpcSid << 32);
    const uint32_t pid = 1002;
    // remote_arg[3] at 0 | invoke_buf[3] at 48 | phy_page at 72 | in0 at 128 | name at 160 | pages at 192
    w[0] = base + 128; w[1] = 12; w[2] = base + 160; w[3] = 8; w[4] = base + 192; w[5] = 16;
    w[6] = 1ull; w[7] = 1ull; w[8] = 1ull;
    w[9] = base; w[10] = 4096;
    w[16] = (uint64_t)pid | ((uint64_t)8 << 32);
    w[17] = 0;
    w[20] = 0x0064706f69647561ull;   // "audiopd\0"
    __asm__ volatile("dsb sy" ::: "memory");
    RpcMsg msg = {pid, pid, 0x3a3, 1, (8u << 24) | (3u << 16), base, 4096};
    const int rc = sheng_adsp_send(ch, &msg, sizeof msg);
    for (int i = 0; i < 30 && __atomic_load_n(&gRpcRet, __ATOMIC_ACQUIRE) == 0x7fffffff; ++i) IOSleep(100);
    IOLog("fuxi audio rpc: create audiopd smmu %#x send %d rx %d ret %#x\n",
          mask, rc, (int)__atomic_load_n(&gRpcRx, __ATOMIC_ACQUIRE),
          (unsigned)__atomic_load_n(&gRpcRet, __ATOMIC_ACQUIRE));
    // fuxi r351: the sensors service shares this channel; hand it over only once the audio PD is created (r346/r350: attaching
    // the sensors PD while audiopd's create was in flight reset the phone)
    __atomic_store_n(&gSharedRpcCh, ch, __ATOMIC_RELEASE);
    map->release();
    md->release();
}

void audioThread(void *, wait_result_t) {
    thread_set_thread_name(current_thread(), "sheng-audio");
    const uint64_t start = nowMs();
    stage(10);
    if (!setupBuffer() || !setupShared()) {fail(10); return;}
    if (!setupSmmu()) {fail(11); return;}
    stage(20);
    if (!setupPins()) {fail(20); return;}
    stage(30);
    if (!setupClocks()) {fail(30); return;}
    if (!setupBus(1)) {fail(31); return;}
    stage(40);
    {   // fuxi probe: who answers a DEVID read on QUP2 SE0, 10 ms and again 100 ms after the reset release
        for (unsigned round = 0; round < 2; ++round) {
            IOSleep(round ? 90 : 10);
            for (uint8_t a = 0x40; a <= 0x42; a += 2) {   // the two amplifiers only (a NACK at 0x41 wedged the engine)
                Cs35Action act = {};
                act.length = 4; act.read_length = 4;   // register 0 (DEVID), 32-bit big endian
                uint32_t v = 0;
                const bool ok = transfer(1, a, act, &v);
                IOLog("fuxi audio scan: round %u addr %#x %s devid %#x\n", round, a, ok ? "ACK" : "no answer", v);
            }
        }
    }
    if (!setupAmps()) {fail(40); return;}
    stage(50);
    static const ShengAdspClient client = {dspState, dspReceive};
    gAudio.channel = sheng_adsp_channel("adsp_apps", kIntentSize, kIntentCount, 0, &client, nullptr);
    if (!gAudio.channel) {fail(50); return;}
    // Publish ShengAudio early (shared pages are ready from stage 10) so audiomxd can open and map
    // the control/ring buffers during early boot instead of permanently giving up before ADSP settles.
    const bool published = publishService();
    startAudioPd();
    if (!waitUp(60000)) {fail(51); return;}
    stage(51);
    if (!dspReady()) return;
    stage(52);
    if (!openGraphs()) return;
    stage(56);
    if (gAudio.toneMs) playTone();
    if (gAudio.mode & 4) micBringUp();
    if (!published) {fail(58); return;}
    __atomic_store_n(&gAudio.ctl->state, gAudio.ctl->state | ShengAudioOutputReady, __ATOMIC_RELEASE);
    __atomic_store_n(&gAudio.serving, 1u, __ATOMIC_RELEASE);
    native_audio_stats[15] = (int32_t)(nowMs() - start);
    stage(60);
    if (gAudio.mode & 8) {
        thread_t thread;
        if (kernel_thread_start(lockSoundThread, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);
    }
    serve(0);
}
}  // namespace

// The plug-in's record of unanswered properties (ShengAudioDiag in the control page), for the log.
extern "C" const ShengAudioDiag *sheng_audio_diag(void) {
    return gAudio.ctl ? reinterpret_cast<const ShengAudioDiag *>(reinterpret_cast<const uint8_t *>(gAudio.ctl) + SHENG_AUDIO_DIAG_OFFSET) : nullptr;
}

extern "C" IOBufferMemoryDescriptor *sheng_audio_memory(uint32_t type) {
    // Shared pages exist from stage 10; hand them out before DSP bring-up finishes so audiomxd's
    // initial plug-in open/map succeeds and subsequent StartIO takes effect as soon as serving begins.
    if (!gAudio.ctl) return nullptr;
    IOBufferMemoryDescriptor *m = type == ShengAudioMemoryControl ? gAudio.control.get() : type == ShengAudioMemoryOutput ? gAudio.outRing.get() :
                                  type == ShengAudioMemoryInput ? gAudio.inRing.get() : nullptr;
    if (m) m->retain();
    return m;
}

// [audio-requests]: the plug-in's last 16 requests, each ms since boot << 4 | selector, oldest first from [16] (the next slot).
extern "C" {volatile uint64_t native_audio_requests[17];}
extern "C" int sheng_audio_request(uint32_t selector) {
    // Accept Start/Stop into gAudio.want once gAudio.ctl exists so early StartIO is picked up by serve().
    if (!gAudio.ctl) return -1;
    const uint64_t slot = __atomic_fetch_add(&native_audio_requests[16], 1, __ATOMIC_RELAXED) % 16;
    native_audio_requests[slot] = nowMs() << 4 | (selector & 15);
    switch (selector) {
    case ShengAudioStartOutput: __atomic_or_fetch(&gAudio.want, ShengAudioOutputRunning, __ATOMIC_ACQ_REL); break;
    case ShengAudioStopOutput: __atomic_and_fetch(&gAudio.want, ~ShengAudioOutputRunning, __ATOMIC_ACQ_REL); break;
    case ShengAudioStartInput: __atomic_or_fetch(&gAudio.want, ShengAudioInputRunning, __ATOMIC_ACQ_REL); break;
    case ShengAudioStopInput: __atomic_and_fetch(&gAudio.want, ~ShengAudioInputRunning, __ATOMIC_ACQ_REL); break;
    default: return -1;
    }
    __atomic_fetch_add(&gAudio.reqSeq, 1u, __ATOMIC_ACQ_REL);
    IOLockLock(gAudio.lock);
    IOLockWakeup(gAudio.lock, &gAudio.ringCount, false);
    IOLockUnlock(gAudio.lock);
    // Wait synchronously (bounded 200 ms) for cold output/input bring-up so StartIO returns with
    // amps and DSP graphs already live and the first short UI click or capture frame is not lost.
    if (__atomic_load_n(&gAudio.serving, __ATOMIC_ACQUIRE)) {
        const uint32_t waitBit = (selector == ShengAudioStartOutput) ? ShengAudioOutputRunning :
                                 (selector == ShengAudioStartInput && gAudio.micReady) ? ShengAudioInputRunning : 0u;
        if (waitBit) {
            for (unsigned i = 0; i < 40u; ++i) {
                if (__atomic_load_n(&gAudio.ctl->state, __ATOMIC_ACQUIRE) & waitBit) break;
                IOSleep(5);
            }
        }
    }
    return 0;
}

namespace {
// fuxi: the plug-in's own record in the control page (ShengAudioDiag, ShengAudioTrace), which sheng printed as [props] and [trace]: every
// property the audio server asked for and the plug-in did not answer, every failing HAL call and C++ throw of VirtualAudio (kind 4 / 8),
// then the IO counters. New entries only, whenever something moved.
char fourcc(uint32_t v, unsigned shift) {const char c = (char)(v >> shift); return c >= 32 && c < 127 ? c : '.';}
void halDiagRows() {
    const ShengAudioDiag *dg = sheng_audio_diag();
    if (!dg) return;
    const ShengAudioTrace *tr = reinterpret_cast<const ShengAudioTrace *>(reinterpret_cast<const uint8_t *>(dg) - SHENG_AUDIO_DIAG_OFFSET +
                                                                         SHENG_AUDIO_TRACE_OFFSET);
    static uint32_t lastDiag, lastTrace, lastWrites, lastVol, lastLoads, lastReq, lastGaps;
    static int32_t lastPri;
    static uint32_t writesQuietTicks;
    const uint32_t dc = dg->count, tc = tr->count, req = (uint32_t)native_audio_requests[16];
    const bool stateChanged = (dc != lastDiag || tc != lastTrace || dg->volume_sets != lastVol ||
                               dg->loads != lastLoads || req != lastReq || dg->gaps != lastGaps ||
                               dg->io_pri != lastPri);
    if (!stateChanged) {
        if (dg->writes == lastWrites && !gAudio.capturing) return;
        if (++writesQuietTicks < 20u) return; // Throttle progress-only rows to every ~5 s (20 x 250 ms).
    }
    writesQuietTicks = 0;
    const uint32_t tbFix = 0u;
    const uint32_t curPeak = __atomic_exchange_n(const_cast<volatile uint32_t *>(&dg->cur_peak), 0u, __ATOMIC_RELAXED);
    const uint32_t dspOut = __atomic_exchange_n(&gWinOutPeak, 0u, __ATOMIC_RELAXED);
    const uint32_t dspIn = __atomic_exchange_n(&gWinInPeak, 0u, __ATOMIC_RELAXED);
    const uint32_t outLate = gAudio.ctl ? gAudio.ctl->out_late : 0u;
    const uint32_t outHoles = gAudio.ctl ? gAudio.ctl->out_holes : 0u;
    char line[256];
    snprintf(line, sizeof line,
             "fuxi hal: loads %u unknown %u trace %u writes %u frames %u gaps %u vol %u/%u peak %u/%u dsp %u/%u late %u/%u clock %u/%d tbfix %u io pri %d tc %d req %u last %#llx",
             dg->loads, dc, tc, dg->writes, dg->frames_total, dg->gaps, dg->volume_milli, dg->volume_sets, curPeak, dg->mix_peak,
             dspOut, dspIn, outLate, outHoles, dg->host_clock, dg->host_clock_result, tbFix, dg->io_pri, dg->io_tc, req,
             (unsigned long long)native_audio_requests[(req + 15) % 16]);
    IOLog("%s\n", line);
    for (uint32_t i = lastDiag; i < dc && i < SHENG_AUDIO_DIAG_SLOTS; ++i) {
        const uint32_t v = dg->selector[i], w = dg->where[i];
        IOLog("fuxi hal: unknown #%u '%c%c%c%c' object %u scope '%c'\n", i, fourcc(v, 24), fourcc(v, 16), fourcc(v, 8), fourcc(v, 0), w >> 24,
              fourcc(w, 0));
    }
    for (uint32_t i = lastTrace; i < tc && i < SHENG_AUDIO_TRACE_SLOTS; ++i) {
        const uint32_t v = tr->entry[i][0], w = tr->entry[i][1];
        IOLog("fuxi hal: trace #%u '%c%c%c%c' %#x where %#x\n", i, fourcc(v, 24), fourcc(v, 16), fourcc(v, 8), fourcc(v, 0), v, w);
    }
    const char *paths = reinterpret_cast<const char *>(dg) - SHENG_AUDIO_DIAG_OFFSET + SHENG_AUDIO_PATHS_OFFSET;
    for (uint32_t i = 0; i < SHENG_AUDIO_PATHS_SLOTS; ++i) {
        char path[SHENG_AUDIO_PATH_BYTES];
        memcpy(path, paths + i * SHENG_AUDIO_PATH_BYTES, sizeof path);
        path[sizeof path - 1] = 0;
        if (path[0]) IOLog("fuxi hal: path failed #%u %s\n", i, path);
    }
    lastDiag = dc; lastTrace = tc; lastWrites = dg->writes; lastVol = dg->volume_sets; lastLoads = dg->loads;
    lastReq = req; lastGaps = dg->gaps; lastPri = dg->io_pri;
}
// fuxi: "fuxi audio:" rows whenever the stats change (every 250 ms for 4 minutes, then every 5 s).
void audioLogThread(void *, wait_result_t) {
    thread_set_thread_name(current_thread(), "fuxi-audio-log");
    int32_t last[16] = {}, lastMic[16] = {}, lastCap[8] = {};
    uint32_t lastAmps[CS35_AMPS][4] = {};
    for (unsigned tick = 0;; ++tick) {
        IOSleep(tick < 960 ? 250 : 5000);
        int32_t s[16], m[16], c[8];
        uint32_t a[CS35_AMPS][4];
        for (unsigned i = 0; i < 16; ++i) {s[i] = native_audio_stats[i]; m[i] = native_mic_stats[i];}
        for (unsigned i = 0; i < 8; ++i) c[i] = native_mic_capture[i];
        for (unsigned i = 0; i < CS35_AMPS; ++i) for (unsigned k = 0; k < 4; ++k) a[i][k] = native_audio_amps[i][k];
        halDiagRows();
        bool changed = memcmp(lastAmps, a, sizeof a) || memcmp(lastMic, m, sizeof m);
        for (unsigned i = 0; i < 8; ++i) {
            if (c[0] >= 7 && i == 3) continue; // Ignore steady-state capture packet counter once ready.
            if (c[i] != lastCap[i]) changed = true;
        }
        for (unsigned i = 0; i < 16; ++i) if (i != 2 && i != 4 && i != 5 && s[i] != last[i]) changed = true;
        if (!changed && (tick % 240) != 0) continue;
        memcpy(last, s, sizeof last); memcpy(lastMic, m, sizeof lastMic); memcpy(lastCap, c, sizeof lastCap); memcpy(lastAmps, a, sizeof lastAmps);
        IOLog("fuxi audio: stage %d dsp %d answers %d map %#x sent %d back %d amps %#x pll %#x err %#x smmu %#x bus %#x/%#x op %#x i2cfail %d io %#x ms %d pa %#llx\n",
              s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12], s[13], s[14], s[15], (unsigned long long)native_audio_pa);
        {
            const ShengAudioDiag *dg = sheng_audio_diag();
            IOLog("fuxi audio svc: state %d ahs %d open %d close %d calls %d refused %d maps %d mapfail %d | hal loads %u writes %u frames %u\n",
                  (int)native_audio_service[0], (int)native_audio_service[6], (int)native_audio_service[1], (int)native_audio_service[2], (int)native_audio_service[3],
                  (int)native_audio_service[4], (int)native_audio_service[5], (int)native_audio_service[8],
                  dg ? dg->loads : 0u, dg ? dg->writes : 0u, dg ? dg->frames_total : 0u);
        }
        for (unsigned i = 0; i < CS35_AMPS; ++i)
            IOLog("fuxi audio: amp %u @%#x devid %#x rev %#x st1 %#x st3 %#x\n", i, cs35_address(i), a[i][0], a[i][1], a[i][2], a[i][3]);
        if (m[0]) IOLog("fuxi mic: stage %d prm %d rail %#x swr %#x link %#x devs %#x id %#x/%#x efuse %#x chip %#x tx %#x va %#x int %#x ms %d\n",
                        m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9], m[10], m[11], m[12], m[15]);
        if (c[0]) IOLog("fuxi mic-cap: stage %d dsp %d ask %d back %d bytes %d peak %d mean %d nz %d ready %d\n",
                        c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7], gAudio.micReady ? 1 : 0);
    }
}
}  // namespace

extern "C" void sheng_audio_probe(void) {
    unsigned mode = 0;
    // fuxi Audio: default mode=5 (serve speakers + bring up WCD938x microphone path;
    // audio=1 is speaker-only, audio=7 adds 1500 ms 750 Hz test tone, audio=0 disables).
    if (!PE_parse_boot_argn("audio", &mode, sizeof mode)) mode = 5;
    if (!mode || mode > 15 || native_audio_stats[0]) return;
    gAudio.mode = mode;
    gAudio.toneMs = (mode & 2) ? 1500 : 0;
    gAudio.atten = 30;
    PE_parse_boot_argn("audio-tone-ms", &gAudio.toneMs, sizeof gAudio.toneMs);
    PE_parse_boot_argn("audio-atten", &gAudio.atten, sizeof gAudio.atten);
    native_audio_stats[0] = 1;
    gAudio.lock = IOLockAlloc();
    gAudio.ringLock = IOSimpleLockAlloc();
    if (!gAudio.lock || !gAudio.ringLock) {fail(2); return;}
    thread_t thread;
    if (kernel_thread_start(audioThread, nullptr, &thread) != KERN_SUCCESS) {fail(3); return;}
    thread_deallocate(thread);
    if (kernel_thread_start(audioLogThread, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);
}

extern "C" ShengAdspChannel *fuxi_fastrpc_channel(void) {
    return __atomic_load_n(&gSharedRpcCh, __ATOMIC_ACQUIRE);
}

extern "C" void fuxi_fastrpc_set_rx(void (*fn)(void *, const uint8_t *, uint32_t)) {
    __atomic_store_n(&gSensorRpcRx, fn, __ATOMIC_RELEASE);
}
