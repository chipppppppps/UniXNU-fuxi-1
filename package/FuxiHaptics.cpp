// SPDX-License-Identifier: BSD-2-Clause-Patent
// Xiaomi 13 (fuxi, SM8550) PM8550B SPMI HV-Haptics driver (qcom,hv-haptics@f000, SID 7, 0xf000 CFG / 0xf100 PATTERN).
// Hardware parameters from fuxi-sm8550.dtsi: T_LRA = 5882 us (175 Hz), vmax = 1200 mV.
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceMemory.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>

extern "C" int fuxi_torch_set(int level_pct);

namespace {
constexpr uint64_t kSpmiCore = 0x0c400000ULL;
constexpr uint64_t kSpmiCnfg = 0x0c42d000ULL;
constexpr uint64_t kSpmiObs  = 0x0c440000ULL;
constexpr uint64_t kSpmiChn  = 0x0c500000ULL;

constexpr uint16_t kSidCfg  = 0x7f0u;  // PM8550B SID 7, HAPTICS_CFG (0xf000)
constexpr uint16_t kSidPtn  = 0x7f1u;  // PM8550B SID 7, HAPTICS_PATTERN (0xf100)
constexpr uint16_t kSidHbst = 0x7f2u;  // PM8550B SID 7, HAP_BOOST (0xf200)
constexpr uint16_t kSidSdam = 0x09du;  // PMK8550 SID 0, hap_cfg_sdam (0x9d00, PBS hBoost control)
constexpr uint16_t kSidFlash = 0x1eeu; // PM8550 SID 1, FLASH_LED (0xee00, 4-ch)

// PM8550 4CH FLASH_LED registers (0xee00)
constexpr uint8_t kFlashTypeReg       = 0x04;
constexpr uint8_t kFlashSubtypeReg    = 0x05;
constexpr uint8_t kFlashChanTimerBase = 0x3e;
constexpr uint8_t kFlashItargetBase   = 0x42;
constexpr uint8_t kFlashModuleEnReg   = 0x46;
constexpr uint8_t kFlashIresReg       = 0x49;
constexpr uint8_t kFlashChanStrobeBase = 0x4a;
constexpr uint8_t kFlashChanEnReg     = 0x4e;

// PMK8550 hap_cfg_sdam PBS registers (0x9d00)
constexpr uint8_t kPbsArgReg     = 0x42;
constexpr uint8_t kPbsTrigSetReg = 0xe5;
constexpr uint8_t kHapVregOnVal  = 0x01;
constexpr uint8_t kHapVregOffVal = 0x02;

// HAP_BOOST registers (0xf200)
constexpr uint8_t kHapHbstRev1         = 0x00;
constexpr uint8_t kHapHbstStatus4      = 0x0b;
constexpr uint8_t kHapHbstHwCtrlFollow = 0x41;
constexpr uint8_t kHapHbstVregEn       = 0x46;

// HAPTICS_CFG registers (0xf000)
constexpr uint8_t kHapCfgRev1        = 0x00;
constexpr uint8_t kHapCfgHpwrIntf    = 0x0b;
constexpr uint8_t kHapCfgFaultSts    = 0x0c;
constexpr uint8_t kHapCfgHwConfig    = 0x0d;
constexpr uint8_t kHapCfgEnCtl       = 0x46;
constexpr uint8_t kHapCfgVmax        = 0x48;
constexpr uint8_t kHapCfgDrvWfSel    = 0x49;
constexpr uint8_t kHapCfgSpmiPlay    = 0x4c;
constexpr uint8_t kHapCfgBrakeMode   = 0x50;
constexpr uint8_t kHapCfgTlraOlHigh  = 0x5c;
constexpr uint8_t kHapCfgTlraOlLow   = 0x5d;
constexpr uint8_t kHapCfgFaultClr    = 0x66;
constexpr uint8_t kHapCfgVsetCfg     = 0x68;

// HAPTICS_PATTERN registers (0xf100)
constexpr uint8_t kHapPtnDirectPlay  = 0x26;

// Official HyperOS 3.0.309.0 fuxi dtbo.img LRA parameters:
// qcom,lra-period-us = 0x16fa (5882 us, 170 Hz), qcom,wf-vmax-mv = 0xe10 (3600 mV),
// qcom,brake-mode = 1 (BRAKE_CLOSE_LOOP), qcom,drv-sig-shape = 1 (WF_SINE), qcom,brake-sig-shape = 1 (WF_SINE).
constexpr uint32_t kFuxiTlraUs = 5882u;
constexpr uint32_t kFuxiVmaxMv = 3600u;

struct Region {
    IOMemoryMap *map = nullptr;
    volatile uint32_t *va = nullptr;
};

bool mapRegion(Region &r, uint64_t pa, uint64_t bytes) {
    IODeviceMemory *d = IODeviceMemory::withRange(pa, bytes);
    r.map = d ? d->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
    OSSafeReleaseNULL(d);
    r.va = r.map ? reinterpret_cast<volatile uint32_t *>(r.map->getVirtualAddress()) : nullptr;
    return r.va != nullptr;
}

inline void barrier() { __asm__ volatile("dsb sy" ::: "memory"); }
inline uint32_t spmiCmd(uint8_t op, uint8_t addr) { return (uint32_t)op << 27 | (uint32_t)addr << 4; }

bool spmiWait(volatile uint32_t *ch) {
    for (unsigned i = 0; i < 100; ++i) {
        const uint32_t status = ch[2];
        if (status) return status == 1;
        IODelay(10);
    }
    return false;
}

Region gObs, gChn;
int gApidCfg = -1, gApidPtn = -1, gApidHbst = -1, gApidSdam = -1, gApidFlash = -1;
bool gReady = false;
bool gTorchReady = false;
int gTorchLevel = 0;
bool gPlaying = false;
uint32_t gCurAmp = 0;
uint64_t gStopDeadline = 0;
IOLock *gLock = nullptr;

bool spmiRead(int apid, uint8_t addr, uint8_t *out) {
    if (apid < 0 || !gObs.va) return false;
    volatile uint32_t *ch = gObs.va + (0x20u * (uint32_t)apid) / 4;
    ch[0] = spmiCmd(1, addr);
    if (!spmiWait(ch)) return false;
    *out = (uint8_t)ch[6];
    return true;
}

bool spmiWrite(int apid, uint8_t addr, uint8_t value) {
    if (apid < 0 || !gChn.va) return false;
    volatile uint32_t *ch = gChn.va + (0x1000u * (uint32_t)apid) / 4;
    ch[4] = value;
    barrier();
    ch[0] = spmiCmd(0, addr);
    return spmiWait(ch);
}

void hwStopLocked() {
    if (!gReady) return;
    (void)spmiWrite(gApidCfg, kHapCfgSpmiPlay, 0x00);
    gPlaying = false;
    gCurAmp = 0;
    gStopDeadline = 0;
}

void hwPlayLocked(uint32_t amp, uint32_t duration_ms) {
    if (!gReady) return;
    if (amp == 0) {
        hwStopLocked();
        return;
    }
    if (amp > 0x7fu) amp = 0x7fu;  // 2's complement positive max for WF_SINE
    if (duration_ms < 10) duration_ms = 10;
    if (duration_ms > 250) duration_ms = 250;

    if (!gPlaying) {
        (void)spmiWrite(gApidCfg, kHapCfgFaultClr, 0x07);
        if (gApidSdam >= 0) {
            (void)spmiWrite(gApidSdam, kPbsArgReg, kHapVregOnVal);
            (void)spmiWrite(gApidSdam, kPbsTrigSetReg, 0x01);
            IODelay(2000);
        } else if (gApidHbst >= 0) {
            (void)spmiWrite(gApidHbst, kHapHbstVregEn, 0x80);
        }
        (void)spmiWrite(gApidCfg, kHapCfgEnCtl, 0x80);
    }
    if (amp != gCurAmp || !gPlaying) {
        (void)spmiWrite(gApidPtn, kHapPtnDirectPlay, (uint8_t)amp);
        gCurAmp = amp;
    }
    if (!gPlaying) {
        // PLAY_EN (bit 7) | BRAKE_EN (bit 3) | DIRECT_PLAY (src = 1) -> crisp closed-loop braking on stop
        (void)spmiWrite(gApidCfg, kHapCfgSpmiPlay, 0x89);
        gPlaying = true;
    }
    clock_interval_to_deadline(duration_ms, kMillisecondScale, &gStopDeadline);
}

void watchdogThread(void *, wait_result_t) {
    IOLockLock(gLock);
    for (;;) {
        if (!gPlaying || gStopDeadline == 0) {
            IOLockSleep(gLock, &gStopDeadline, THREAD_UNINT);
            continue;
        }
        const uint64_t now = mach_absolute_time();
        if (now >= gStopDeadline) {
            hwStopLocked();
            continue;
        }
        IOLockSleepDeadline(gLock, &gStopDeadline, gStopDeadline, THREAD_UNINT);
    }
}

bool initHardware() {
    Region core = {}, cnfg = {};
    if (!mapRegion(core, kSpmiCore, 0x3000) || !mapRegion(cnfg, kSpmiCnfg, 0x2000)) {
        IOLog("[fuxi-haptics] spmi core/cnfg map failed\n");
        if (core.map) core.map->release();
        if (cnfg.map) cnfg.map->release();
        return false;
    }
    const uint32_t count = core.va[0x4 / 4] & 0x7ffu;
    int cfgApid = -1, ptnApid = -1, hbstApid = -1, sdamApid = -1, flashApid = -1;
    uint16_t flashPpid = 0;
    for (uint32_t i = 0; i < count && i < 1024; ++i) {
        const uint32_t map = core.va[(0x2000 + 4 * i) / 4];
        const uint16_t ppid = (uint16_t)((map >> 8) & 0xfffu);
        const int owner = (int)(cnfg.va[i] & 7u);
        if (ppid == kSidCfg && (cfgApid < 0 || owner == 0)) cfgApid = (int)i;
        if (ppid == kSidPtn && (ptnApid < 0 || owner == 0)) ptnApid = (int)i;
        if (ppid == kSidHbst && (hbstApid < 0 || owner == 0)) hbstApid = (int)i;
        if (ppid == kSidSdam && (sdamApid < 0 || owner == 0)) sdamApid = (int)i;
        if (ppid == kSidFlash && (flashApid < 0 || owner == 0)) { flashApid = (int)i; flashPpid = ppid; }
        else if (flashApid < 0 && (ppid & 0xffu) == 0xeeu) { flashApid = (int)i; flashPpid = ppid; }
    }
    core.map->release();
    cnfg.map->release();

    if (cfgApid < 0 || ptnApid < 0) {
        IOLog("[fuxi-haptics] apid missing cfg=%d ptn=%d hbst=%d sdam=%d flash=%d count=%u\n", cfgApid, ptnApid, hbstApid, sdamApid, flashApid, count);
        return false;
    }
    int hi = cfgApid > ptnApid ? cfgApid : ptnApid;
    if (hbstApid > hi) hi = hbstApid;
    if (sdamApid > hi) hi = sdamApid;
    if (flashApid > hi) hi = flashApid;
    const uint32_t maxApid = (uint32_t)hi;
    if (!mapRegion(gObs, kSpmiObs, 0x20ull * (maxApid + 1)) ||
        !mapRegion(gChn, kSpmiChn, 0x1000ull * (maxApid + 1))) {
        IOLog("[fuxi-haptics] spmi obs/chn map failed maxApid=%u\n", maxApid);
        return false;
    }
    gApidCfg = cfgApid;
    gApidPtn = ptnApid;
    gApidHbst = hbstApid;
    gApidSdam = sdamApid;
    gApidFlash = flashApid;
    if (gApidFlash >= 0) {
        uint8_t fType = 0, fSub = 0;
        (void)spmiRead(gApidFlash, kFlashTypeReg, &fType);
        (void)spmiRead(gApidFlash, kFlashSubtypeReg, &fSub);
        gTorchReady = (fType == 0x18u && fSub == 0x07u);
        IOLog("[fuxi-torch] apid=%d ppid=0x%x type=0x%x subtype=0x%x ready=%d\n",
              gApidFlash, flashPpid, fType, fSub, gTorchReady ? 1 : 0);
    }

    uint8_t rev1 = 0, hwCfg = 0, fault = 0, hpwr = 0;
    uint8_t hRev = 0, hFol = 0, hEn = 0, hSt4 = 0;
    (void)spmiRead(gApidCfg, kHapCfgRev1, &rev1);
    (void)spmiRead(gApidCfg, kHapCfgHwConfig, &hwCfg);
    (void)spmiRead(gApidCfg, kHapCfgFaultSts, &fault);
    (void)spmiRead(gApidCfg, kHapCfgHpwrIntf, &hpwr);
    if (gApidHbst >= 0) {
        (void)spmiRead(gApidHbst, kHapHbstRev1, &hRev);
        (void)spmiRead(gApidHbst, kHapHbstHwCtrlFollow, &hFol);
        (void)spmiRead(gApidHbst, kHapHbstVregEn, &hEn);
        (void)spmiRead(gApidHbst, kHapHbstStatus4, &hSt4);
    }

    const bool isHv = (hwCfg & 0x02u) != 0;
    const uint8_t vmaxReg = (uint8_t)(kFuxiVmaxMv / (isHv ? 50u : 32u));
    const uint32_t tlraCode = kFuxiTlraUs / 5u;  // 1176 = 0x498

    bool ok = true;
    bool sdamOk = false;
    if (gApidSdam >= 0) {
        sdamOk = spmiWrite(gApidSdam, kPbsArgReg, kHapVregOnVal) &&
                 spmiWrite(gApidSdam, kPbsTrigSetReg, 0x01);
        IOSleep(5);
    }
    ok = ok && spmiWrite(gApidCfg, kHapCfgFaultClr, 0x07);
    ok = ok && spmiWrite(gApidCfg, kHapCfgVmax, vmaxReg);
    ok = ok && spmiWrite(gApidCfg, kHapCfgDrvWfSel, 0x01);      // WF_SINE = 1, 2's complement
    ok = ok && spmiWrite(gApidCfg, kHapCfgBrakeMode, 0x41);     // open-loop brake, WF_SINE = 1
    ok = ok && spmiWrite(gApidCfg, kHapCfgTlraOlHigh, (uint8_t)((tlraCode >> 8) & 0x0fu));
    ok = ok && spmiWrite(gApidCfg, kHapCfgTlraOlLow, (uint8_t)(tlraCode & 0xffu));
    ok = ok && spmiWrite(gApidCfg, kHapCfgVsetCfg, 0x00);       // internal hBoost VREG_RDY
    ok = ok && spmiWrite(gApidCfg, kHapCfgEnCtl, 0x80);         // HAPTICS_EN

    IOLog("[fuxi-haptics] init=%d cfg=%d ptn=%d hbst=%d sdam=%d(ok=%d) rev=0x%x hw=0x%x hv=%d fault=0x%x hpwr=0x%x hbst(r=0x%x f=0x%x e=0x%x s=0x%x) vmax=%u\n",
          ok ? 1 : 0, cfgApid, ptnApid, hbstApid, sdamApid, sdamOk ? 1 : 0, rev1, hwCfg, isHv ? 1 : 0, fault, hpwr, hRev, hFol, hEn, hSt4, vmaxReg);
    return ok;
}

void initThread(void *, wait_result_t) {
    IOSleep(15000);  // after early-boot serial burst so [fuxi-haptics] logs are never dropped
    gLock = IOLockAlloc();
    if (!gLock) { thread_terminate(current_thread()); return; }
    if (!initHardware()) { thread_terminate(current_thread()); return; }
    gReady = true;
    thread_t wd = nullptr;
    if (kernel_thread_start(watchdogThread, nullptr, &wd) == KERN_SUCCESS) thread_deallocate(wd);
    // Short 40 ms crisp boot click (at 3600 mV vmax with closed-loop braking).
    IOLockLock(gLock);
    hwPlayLocked(0x50u, 40u);
    IOLockWakeup(gLock, &gStopDeadline, false);
    IOLockUnlock(gLock);
    IOSleep(20);
    uint8_t faultMid = 0, hpwrMid = 0, playMid = 0, hEnMid = 0;
    (void)spmiRead(gApidCfg, kHapCfgFaultSts, &faultMid);
    (void)spmiRead(gApidCfg, kHapCfgHpwrIntf, &hpwrMid);
    (void)spmiRead(gApidCfg, kHapCfgSpmiPlay, &playMid);
    if (gApidHbst >= 0) (void)spmiRead(gApidHbst, kHapHbstVregEn, &hEnMid);
    IOSleep(80);
    uint8_t faultAfter = 0, hpwrAfter = 0;
    (void)spmiRead(gApidCfg, kHapCfgFaultSts, &faultAfter);
    (void)spmiRead(gApidCfg, kHapCfgHpwrIntf, &hpwrAfter);
    IOLog("[fuxi-haptics] boot-buzz mid(play=0x%x fault=0x%x hpwr=0x%x hEn=0x%x) after(fault=0x%x hpwr=0x%x)\n",
          playMid, faultMid, hpwrMid, hEnMid, faultAfter, hpwrAfter);
    thread_terminate(current_thread());
}
}  // namespace

static uint32_t gSetCalls = 0;
extern "C" int fuxi_haptics_set(uint32_t amp, uint32_t duration_ms) {
    if (!gReady || !gLock) return -1;
    if (gSetCalls < 12) IOLog("[fuxi-haptics] set #%u amp=%u dur=%u\n", gSetCalls, amp, duration_ms);
    ++gSetCalls;
    IOLockLock(gLock);
    hwPlayLocked(amp, duration_ms);
    IOLockWakeup(gLock, &gStopDeadline, false);
    IOLockUnlock(gLock);
    return 0;
}

extern "C" int fuxi_torch_get(void) {
    return gTorchLevel;
}

extern "C" int fuxi_torch_set(int level_pct) {
    if (!gTorchReady || !gLock || gApidFlash < 0) return -1;
    if (level_pct < 0) level_pct = 0;
    if (level_pct > 100) level_pct = 100;
    IOLockLock(gLock);
    bool ok = true;
    if (level_pct == 0) {
        ok = ok && spmiWrite(gApidFlash, kFlashChanEnReg, 0x00);
        ok = ok && spmiWrite(gApidFlash, kFlashModuleEnReg, 0x00);
        gTorchLevel = 0;
        IOLog("[fuxi-torch] off ok=%d\n", ok ? 1 : 0);
    } else {
        // Safe continuous torch current: 25..200 mA per channel (ch0 + ch1)
        const uint32_t ma = 25u + ((uint32_t)(level_pct - 1) * 175u) / 99u;
        const uint8_t itarg = (ma > 5u) ? (uint8_t)(ma / 5u - 1u) : 0u;
        ok = ok && spmiWrite(gApidFlash, kFlashChanEnReg, 0x00);
        ok = ok && spmiWrite(gApidFlash, kFlashModuleEnReg, 0x80);
        ok = ok && spmiWrite(gApidFlash, kFlashIresReg, 0x0f); // 5 mA/step for 4CH
        for (uint8_t ch = 0; ch < 2; ++ch) {
            ok = ok && spmiWrite(gApidFlash, (uint8_t)(kFlashItargetBase + ch), itarg);
            ok = ok && spmiWrite(gApidFlash, (uint8_t)(kFlashChanTimerBase + ch), 0x00);
            ok = ok && spmiWrite(gApidFlash, (uint8_t)(kFlashChanStrobeBase + ch), 0x01); // SW strobe, active-high
        }
        ok = ok && spmiWrite(gApidFlash, kFlashChanEnReg, 0x03); // enable ch0 + ch1
        gTorchLevel = level_pct;
        IOLog("[fuxi-torch] on level=%d ma=%u itarg=%u ok=%d\n", level_pct, ma, itarg, ok ? 1 : 0);
    }
    IOLockUnlock(gLock);
    return ok ? 0 : -1;
}

extern "C" void fuxi_haptics_probe(void) {
    unsigned disable = 0;
    if (PE_parse_boot_argn("no-haptics", &disable, sizeof disable) && disable) return;
    thread_t th = nullptr;
    if (kernel_thread_start(initThread, nullptr, &th) == KERN_SUCCESS) thread_deallocate(th);
}
