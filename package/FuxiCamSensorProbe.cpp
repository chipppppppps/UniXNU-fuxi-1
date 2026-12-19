// SPDX-License-Identifier: BSD-2-Clause-Patent
// Xiaomi 13 (fuxi, SM8550) camera sensors: power-up, I2C identification, power-down. fuxi round 342.
//
// Rewritten after scyx2611/fuxi-ios (MIT) xnu/fuxi-camera/fuxi_camera.c + fuxi_camera_proto.h, which runs these four sensors
// on the real phone. Pins, rails and voltages are that driver's (taken there from the phone's live device tree):
//   wide   IMX800  (0x10)  mclk 102 reset 118 avdd 69 avdd2 66 i2c 112/113  rails bobb2 ldom4 ldom7 ldom2 ldoc2
//   front  OV32C   (0x10, AON 0x18) mclk 104 reset 120          i2c 208/209  rails ldom3 ldom5 ldom1
//   ultra  OV13B10 (0x36)  mclk 101 reset 117 avdd 91          i2c 110/111  rails bobb2 ldoc1 ldoc2
//   tele   S5K3K1  (0x2d)  mclk 103 reset 119 avdd 57          i2c 114/115  rails bobb1 bobb2 ldob14 ldoc2 ldob16 ldob11
// I2C is done by hand on the TLMM pins (open drain through the pin's pull-up), so no CCI clocks are needed to identify.
// The r33x probe (WL2866D on hub I2C, 12 rails voted at once with guessed voltages) reset the phone and found nothing.
// Rails are voted one at a time; shared rails (bob, ldob14, ldob16, ldoc2) are never switched off again.
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>
extern "C" {
#include "TouchBoard.h"
#include "SmmuBypass.h"
}
#include "AppsSmmuLock.h"
#include "FuxiOv13b10Regs.h"
#include "FuxiAllSensorsRegs.h"

extern "C" int fuxi_cam_rail(const char *name, uint32_t mv, uint32_t mode, int on);   // AudioProbe.cpp

namespace {
constexpr uint64_t kGccWindow = 0x124000ULL;   // GCC 0x100000 + 0x24000
constexpr uint32_t kGccCamAhb = 0x2004u, kGccCamXo = 0x2028u;
constexpr uint64_t kTlmmBase = 0x0f100000ULL;
constexpr uint64_t kCamCcBase = 0x0ade0000ULL;
constexpr uint32_t kTitanGdscr = 0x14058u, kGdscClk = 0x1419cu;
constexpr uint32_t kHpm = 7, kBobAuto = 6;
constexpr unsigned kNone = 0xffffu;

struct Rail {const char *name; uint32_t mv, mode; bool shared;};
struct Sensor {
    const char *name; uint8_t slave, aon; unsigned mclk, reset, avdd, avdd2, sda, scl, mclkMa; uint32_t mclkRcg, mclkCbcr;
    uint16_t idReg; uint8_t idBytes; unsigned rails; Rail rail[6];
};
const Sensor kSensors[4] = {
    {"wide-imx800", 0x10, 0, 102, 118, 69, 66, 112, 113, 6, 0x15260u, 0x1538cu, 0x0016, 2, 5,
     {{"bobb2", 3104, kBobAuto, true}, {"ldom4", 3104, kHpm, false}, {"ldom7", 3104, kHpm, false}, {"ldom2", 1104, kHpm, false},
      {"ldoc2", 1800, kHpm, true}}},
    {"front-ov32c", 0x10, 0x18, 104, 120, kNone, kNone, 208, 209, 4, 0x154c0u, 0x155ecu, 0x300a, 3, 3,
     {{"ldom3", 2800, kHpm, false}, {"ldom5", 1800, kHpm, false}, {"ldom1", 1104, kHpm, false}}},
    {"ultra-ov13b10", 0x36, 0, 101, 117, 91, kNone, 110, 111, 6, 0x15130u, 0x1525cu, 0x300a, 3, 3,
     {{"bobb2", 3104, kBobAuto, true}, {"ldoc1", 1200, kHpm, false}, {"ldoc2", 1800, kHpm, true}}},
    {"tele-s5k3k1", 0x2d, 0, 103, 119, 57, kNone, 114, 115, 6, 0x15390u, 0x154bcu, 0x0000, 2, 6,
     {{"bobb1", 3600, kBobAuto, true}, {"bobb2", 3104, kBobAuto, true}, {"ldob14", 3104, kHpm, true}, {"ldoc2", 1800, kHpm, true},
      {"ldob16", 3104, kHpm, true}, {"ldob11", 1056, kHpm, false}}},
};

struct Region {IOMemoryMap *map = nullptr; uintptr_t va = 0;};
bool mapRegion(uint64_t pa, uint64_t bytes, Region &r) {
    IODeviceMemory *d = IODeviceMemory::withRange(pa, bytes);
    r.map = d ? d->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
    OSSafeReleaseNULL(d);
    r.va = r.map ? r.map->getVirtualAddress() : 0;
    return r.va != 0;
}
void unmapRegion(Region &r) {OSSafeReleaseNULL(r.map); r.va = 0;}
inline uint32_t rd32(uintptr_t b, uint32_t o) {uint32_t v = *reinterpret_cast<volatile uint32_t *>(b + o); __asm__ volatile("dsb ld" ::: "memory"); return v;}
inline void wr32(uintptr_t b, uint32_t o, uint32_t v) {__asm__ volatile("dsb st" ::: "memory"); *reinterpret_cast<volatile uint32_t *>(b + o) = v; __asm__ volatile("dsb st" ::: "memory");}
bool waitBits(uintptr_t b, uint32_t o, uint32_t mask, uint32_t want, unsigned us) {
    for (unsigned t = 0; t < us; t += 10) {if ((rd32(b, o) & mask) == want) return true; IODelay(10);}
    return (rd32(b, o) & mask) == want;
}

// TLMM: CTL +0 (pull [1:0], func [5:2], drive [8:6], OE 9, eGPIO present 11 / enable 12), IO +4 (IN 0, OUT 1).
uintptr_t gTlmm;
uint32_t ctlOf(unsigned g) {return rd32(gTlmm, g * 0x1000u);}
uint32_t pinCtl(uint32_t found, unsigned func, unsigned ma, unsigned pull, bool out) {
    const uint32_t egpio = (found & (1u << 11)) ? (1u << 11) | (1u << 12) : 0u;
    return egpio | (out ? 1u << 9 : 0u) | (((ma / 2u - 1u) & 7u) << 6) | (func & 0xfu) << 2 | (pull & 3u);
}
void pinOut(unsigned g, bool high) {
    wr32(gTlmm, g * 0x1000u + 4, high ? 2u : 0u);
    wr32(gTlmm, g * 0x1000u, pinCtl(ctlOf(g), 0, 2, 0, true));
}
// I2C line: released = input with pull-up, low = output 0.
void line(unsigned g, bool high) {wr32(gTlmm, g * 0x1000u, pinCtl(ctlOf(g), 0, 2, 3, !high));}
bool level(unsigned g) {return rd32(gTlmm, g * 0x1000u + 4) & 1u;}

struct Bus {unsigned sda, scl; unsigned stuck;};
void half() {IODelay(5);}
bool sclHigh(Bus &b) {line(b.scl, true); for (unsigned w = 0; !level(b.scl); ++w) {if (w > 200) {b.stuck++; return false;} half();} return true;}
void start(Bus &b) {line(b.sda, true); sclHigh(b); half(); line(b.sda, false); half(); line(b.scl, false); half();}
void stop(Bus &b) {line(b.sda, false); half(); sclHigh(b); half(); line(b.sda, true); half();}
int bit(Bus &b, int out) {line(b.sda, out); half(); if (!sclHigh(b)) return -1; half(); const int in = level(b.sda); line(b.scl, false); return in;}
int writeByte(Bus &b, uint8_t v) {for (int i = 7; i >= 0; --i) if (bit(b, (v >> i) & 1) < 0) return -1; const int a = bit(b, 1); return a < 0 ? -1 : !a;}
int readByte(Bus &b, bool more) {unsigned v = 0; for (int i = 0; i < 8; ++i) {const int x = bit(b, 1); if (x < 0) return -1; v = v << 1 | (unsigned)x;} return bit(b, !more) < 0 ? -1 : (int)v;}
bool idle(Bus &b) {line(b.sda, true); line(b.scl, true); half(); return level(b.sda) && level(b.scl);}
// Probe by address-only write (the EEPROM range 0x50-0x5f is never probed).
bool ack(Bus &b, uint8_t a) {if (!idle(b)) return false; start(b); const int r = writeByte(b, (uint8_t)(a << 1)); stop(b); return r == 1;}
bool read16(Bus &b, uint8_t a, uint16_t reg, uint8_t *in, unsigned n) {
    if (!idle(b)) return false;
    start(b);
    bool ok = writeByte(b, (uint8_t)(a << 1)) == 1 && writeByte(b, (uint8_t)(reg >> 8)) == 1 && writeByte(b, (uint8_t)reg) == 1;
    if (ok) {start(b); ok = writeByte(b, (uint8_t)(a << 1 | 1)) == 1;}
    for (unsigned i = 0; ok && i < n; ++i) {const int v = readByte(b, i + 1 < n); if (v < 0) ok = false; else in[i] = (uint8_t)v;}
    stop(b);
    return ok;
}
bool write16(Bus &b, uint8_t a, uint16_t reg, uint8_t v) {
    if (!idle(b)) return false;
    start(b);
    const bool ok = writeByte(b, (uint8_t)(a << 1)) == 1 && writeByte(b, (uint8_t)(reg >> 8)) == 1 && writeByte(b, (uint8_t)reg) == 1 &&
        writeByte(b, v) == 1;
    stop(b);
    return ok;
}

bool branchOn(uintptr_t base, uint32_t o) {
    const uint32_t v = rd32(base, o);
    if ((v & 2u) ? (v & 1u) : !(v & (1u << 31))) return true;   // hw-gated branches only need ENABLE
    wr32(base, o, v | 1u);
    return (rd32(base, o) & 2u) ? true : waitBits(base, o, 1u << 31, 0, 2000);
}

void setRcgCfg(uintptr_t b, uint32_t rcg, uint32_t cfg) {
    wr32(b, rcg + 4, cfg);
    wr32(b, rcg, rd32(b, rcg) | 1u);
    waitBits(b, rcg, 1u, 0u, 2000);
}

bool enableCamPll0(uintptr_t camcc) {
    if (rd32(camcc, 0x0u) & (1u << 31)) return true; // already locked
    wr32(camcc, 0x00u, 0x00000000u); // MODE: reset
    wr32(camcc, 0x04u, 0x00000000u); // OPMODE = STANDBY
    wr32(camcc, 0x10u, 0x3eu);       // L_VAL = 62 (1200 MHz)
    wr32(camcc, 0x14u, 0x8000u);     // ALPHA_VAL = 0.5
    wr32(camcc, 0x18u, 0x00008403u); // USER_CTL: OUT_MAIN + OUT_EVEN
    wr32(camcc, 0x1cu, 0x00000005u); // USER_CTL_U
    wr32(camcc, 0x20u, 0x20485699u); // CONFIG_CTL
    wr32(camcc, 0x24u, 0x00182261u); // CONFIG_CTL_U
    wr32(camcc, 0x28u, 0x82aa299cu); // CONFIG_CTL_U1
    wr32(camcc, 0x2cu, 0x00000000u); // TEST_CTL
    wr32(camcc, 0x30u, 0x00000003u); // TEST_CTL_U
    wr32(camcc, 0x34u, 0x00009000u); // TEST_CTL_U1
    wr32(camcc, 0x38u, 0x00000034u); // TEST_CTL_U2
    wr32(camcc, 0x00u, 0x00000004u); // MODE: RESET_N
    wr32(camcc, 0x04u, 0x00000001u); // OPMODE = RUN
    if (!waitBits(camcc, 0x00u, 1u << 31, 1u << 31, 5000)) return false;
    wr32(camcc, 0x00u, 0x00000005u); // MODE: RESET_N | OUTCTRL
    return true;
}

static constexpr size_t kCamDmaBytes = 16u * 1024u * 1024u;
static IOBufferMemoryDescriptor *gCamDmaBuf = nullptr;
static uint64_t gCamDmaPa = 0;
static int32_t gStreamActive = 0, gWorkerRunning = 0;
static IOLock *gStreamLock = nullptr;
struct StreamGuard {
    StreamGuard() { IOLockLock(gStreamLock); }
    ~StreamGuard() { IOLockUnlock(gStreamLock); }
};
static uint32_t gActiveSensor = 0xffffffffu, gActiveMode = 0xffffffffu;
static uint32_t gActiveW = 2104u, gActiveH = 1560u, gActiveStride = 2640u;
static uint32_t gAecExp = 0x0600u, gAecGain = 0x0400u;
static Region gLiveGcc{}, gLiveTlmm{}, gLiveCamcc{}, gLivePhy{}, gLiveCsid{}, gLiveVfe{};

static bool write16_2(Bus &b, uint8_t slave, uint16_t reg, uint16_t val) {
    if (!idle(b)) return false;
    start(b);
    const bool ok = writeByte(b, (uint8_t)(slave << 1)) == 1 && writeByte(b, (uint8_t)(reg >> 8)) == 1 &&
                    writeByte(b, (uint8_t)reg) == 1 && writeByte(b, (uint8_t)(val >> 8)) == 1 &&
                    writeByte(b, (uint8_t)val) == 1;
    stop(b);
    return ok;
}

static unsigned applyRegs(Bus &b, uint8_t slave, const CamReg16 *regs, size_t n) {
    unsigned ok = 0;
    for (size_t i = 0; i < n; ++i) {
        const bool w = (regs[i].bytes == 2) ? write16_2(b, slave, regs[i].reg, regs[i].val)
                                            : write16(b, slave, regs[i].reg, (uint8_t)regs[i].val);
        if (w) ++ok;
        if (regs[i].delayMs) IOSleep(regs[i].delayMs);
    }
    return ok;
}

// IMX800 modes 2/3: vendor CalculateExposure, 0x4004..0x401c.
// Q8 gain -> floor(16384 - 16384 / gain). Keep AEC bounds at 1x..15x.
static uint16_t imx800GainCode(uint32_t gainQ8) {
    if (gainQ8 < 256u) gainQ8 = 256u;
    if (gainQ8 > 3840u) gainQ8 = 3840u;
    return (uint16_t)(16384u - (16384u * 256u + gainQ8 - 1u) / gainQ8);
}

static bool imx800Exposure508(Bus &b, uint8_t slave, uint32_t exp, uint32_t gainQ8, bool probe) {
    const uint16_t code = imx800GainCode(gainQ8);
    bool ok = write16(b, slave, 0x0202, (uint8_t)(exp >> 8));
    ok &= write16(b, slave, 0x0203, (uint8_t)exp);
    ok &= write16(b, slave, 0x0204, (uint8_t)(code >> 8));
    ok &= write16(b, slave, 0x0205, (uint8_t)code);
    if (probe) {
        uint8_t r[4] = {};
        const bool rd = read16(b, slave, 0x0202, r, sizeof(r));
        IOLog("[fuxi-cam] LIGHT508 exp=%x gainQ8=%x code=%x wr=%u rd=%u readExp=%x readCode=%x\n",
              exp, gainQ8, (unsigned)code, (unsigned)ok, (unsigned)rd,
              ((unsigned)r[0] << 8) | r[1], ((unsigned)r[2] << 8) | r[3]);
    }
    return ok;
}

static void aecStep(void) {
    if (!gCamDmaBuf || !gLiveTlmm.va || gActiveSensor >= 4) return;
    const uint8_t *src = static_cast<const uint8_t *>(gCamDmaBuf->getBytesNoCopy());
    if (!src) return;
    uint32_t sum = 0, cnt = 0;
    const uint32_t y0 = gActiveH / 4u, y1 = (gActiveH * 3u) / 4u;
    const uint32_t x0 = gActiveW / 4u, x1 = (gActiveW * 3u) / 4u;
    const uint32_t ys = (y1 - y0) / 8u ? (y1 - y0) / 8u : 1u;
    const uint32_t xs = (x1 - x0) / 8u ? (x1 - x0) / 8u : 1u;
    for (uint32_t y = y0; y < y1; y += ys) {
        const size_t row = (size_t)y * (size_t)gActiveStride;
        for (uint32_t x = x0; x < x1; x += xs) {
            sum += src[row + ((size_t)(x >> 2) * 5u) + (x & 3u)];
            ++cnt;
        }
    }
    const uint32_t avg = cnt ? (sum / cnt) : 16u;
    // Frame lengths from the programmed mode tables. Leave room for readout.
    const uint32_t maxExp =
        gActiveSensor == 0 ? (gActiveMode == 1 ? 0x0e9eu : 0x1d3cu) - 48u :
        gActiveSensor == 1 ? 0x0a20u :
        gActiveSensor == 2 ? (gActiveMode == 1 ? 0x0633u : gActiveMode == 2 ? 0x0c66u : 0x063eu) - 8u :
                            (gActiveMode == 1 ? 0x08cau : 0x1194u) - 16u;
    uint32_t exp = gAecExp, gain = gAecGain;
    if (avg < 56u) {
        if (exp < maxExp) exp = (exp * 5u) / 4u + 16u;
        else if (gain < 0x0f00u) gain = (gain * 5u) / 4u + 16u;
        if (exp > maxExp) exp = maxExp;
        if (gain > 0x0f00u) gain = 0x0f00u;
    } else if (avg > 96u) {
        if (gain > 0x0100u) gain = (gain * 4u) / 5u;
        else if (exp > 0x0020u) exp = (exp * 4u) / 5u;
        if (gain < 0x0100u) gain = 0x0100u;
        if (exp < 0x0020u) exp = 0x0020u;
    } else {
        return;
    }
    if (gActiveSensor == 1 && gAecExp == maxExp && gAecGain == 0xf00u) {
        static unsigned readCount510;
        if ((readCount510++ % 32u) == 0) {
            const Sensor &front = kSensors[1];
            Bus bus = {front.sda, front.scl, 0};
            uint8_t lines[3]={}, analog[2]={}, vts[2]={};
            bool ok=read16(bus,front.slave,0x3500,lines,3);
            ok &= read16(bus,front.slave,0x3508,analog,2);
            ok &= read16(bus,front.slave,0x380e,vts,2);
            IOLog("[fuxi-cam] FRONT510 rd=%u avg=%u exp=%x gain=%x vts=%x\n",
                  (unsigned)ok,avg,(unsigned)(lines[0]<<16|lines[1]<<8|lines[2]),
                  (unsigned)(analog[0]<<8|analog[1]),(unsigned)(vts[0]<<8|vts[1]));
        }
    }
    if (exp == gAecExp && gain == gAecGain) return;
    const Sensor &s = kSensors[gActiveSensor];
    Bus b = {s.sda, s.scl, 0};
    if (gActiveSensor == 1) {
        // OV32C: direct 16-bit line count (<= VTS 0x0a36) + group-hold 0x3208
        (void)write16(b, s.slave, 0x3208, 0x00);
        (void)write16(b, s.slave, 0x3500, 0x00);
        (void)write16(b, s.slave, 0x3501, (uint8_t)((exp >> 8) & 0xffu));
        (void)write16(b, s.slave, 0x3502, (uint8_t)(exp & 0xffu));
        (void)write16(b, s.slave, 0x3508, (uint8_t)((gain >> 8) & 0x1fu));
        (void)write16(b, s.slave, 0x3509, (uint8_t)(gain & 0xffu));
        (void)write16(b, s.slave, 0x3208, 0x10);
        (void)write16(b, s.slave, 0x3208, 0xa0);
    } else if (gActiveSensor == 2) {
        (void)write16(b, s.slave, 0x3500, 0x00);
        (void)write16(b, s.slave, 0x3501, (uint8_t)(exp >> 8));
        (void)write16(b, s.slave, 0x3502, (uint8_t)(exp & 0xffu));
        (void)write16(b, s.slave, 0x3508, (uint8_t)((gain >> 8) & 0x1fu));
        (void)write16(b, s.slave, 0x3509, (uint8_t)(gain & 0xffu));
    } else if (gActiveSensor == 3) {
        (void)write16_2(b, s.slave, 0x0202, (uint16_t)exp);
        (void)write16_2(b, s.slave, 0x0204, (uint16_t)(gain >> 3));
    } else if (gActiveSensor == 0) {
        if (!imx800Exposure508(b, s.slave, exp, gain, gain != gAecGain)) return;
    }
    gAecExp = exp;
    gAecGain = gain;
}

// CSIPHY v2.1.2 on fuxi. Register values from Qualcomm camera-kernel
// cam_csiphy_2_1_2_hwreg.h (common, 3.0 Gsym/s, three-phase lane settings).
// IMX800 mode 2/3 PLL: 19.2 MHz * 1208 / 4 / 2 = 2899.2 MHz.
static void setupImx800Phy(uintptr_t phy) {
    struct Setting { uint16_t offset; uint8_t value, delayUs; };
    static const Setting settings[] = {
        {0x1084,0x00,0}, {0x108c,0x00,1}, {0x101c,0x7a,0}, {0x1018,0x01,0},
        {0x0268,0xf1,0}, {0x0294,0x01,0}, {0x0288,0x20,0}, {0x0278,0x17,0},
        {0x026c,0x3d,0}, {0x028c,0x30,0}, {0x0270,0x01,0}, {0x0274,0x00,0},
        {0x0668,0xf1,0}, {0x0694,0x01,0}, {0x0688,0x20,0}, {0x0678,0x17,0},
        {0x066c,0x3d,0}, {0x068c,0x30,0}, {0x0670,0x01,0}, {0x0674,0x00,0},
        {0x0a68,0xf1,0}, {0x0a94,0x01,0}, {0x0a88,0x20,0}, {0x0a78,0x17,0},
        {0x0a6c,0x3d,0}, {0x0a8c,0x30,0}, {0x0a70,0x01,0}, {0x0a74,0x00,10},
        {0x020c,0x20,0}, {0x0208,0x00,0}, {0x0210,0x00,0}, {0x0214,0x00,0},
        {0x060c,0x20,0}, {0x0608,0x00,0}, {0x0610,0x00,0}, {0x0614,0x00,0},
        {0x0a0c,0x20,0}, {0x0a08,0x00,0}, {0x0a10,0x00,0}, {0x0a14,0x00,0},
        {0x02f4,0x00,0}, {0x02f8,0x00,0}, {0x02fc,0x00,0}, {0x02f0,0xef,3},
        {0x06f4,0x00,0}, {0x06f8,0x00,0}, {0x06fc,0x00,0}, {0x06f0,0xef,3},
        {0x0af4,0x00,0}, {0x0af8,0x00,0}, {0x0afc,0x00,0}, {0x0af0,0xef,3},
        {0x0204,0x00,0}, {0x02e4,0x00,0}, {0x02e8,0x7f,0}, {0x02ec,0x7f,0},
        {0x0218,0x3e,0}, {0x021c,0x41,0}, {0x0220,0x41,0}, {0x0224,0x7f,0},
        {0x0228,0x00,0}, {0x022c,0x00,0}, {0x0264,0x01,0}, {0x0244,0xb2,0},
        {0x0310,0x35,0}, {0x02bc,0xd0,0}, {0x0254,0x00,0}, {0x0240,0x00,0},
        {0x0260,0xa8,0}, {0x0284,0x00,0}, {0x0290,0x02,0}, {0x0604,0x00,0},
        {0x06e4,0x00,0}, {0x06e8,0x7f,0}, {0x06ec,0x7f,0}, {0x0618,0x3e,0},
        {0x061c,0x41,0}, {0x0620,0x41,0}, {0x0624,0x7f,0}, {0x0628,0x00,0},
        {0x062c,0x00,0}, {0x0664,0x01,0}, {0x0644,0xb2,0}, {0x0710,0x35,0},
        {0x06bc,0xd0,0}, {0x0654,0x00,0}, {0x0640,0x00,0}, {0x0660,0xa8,0},
        {0x0684,0x00,0}, {0x0690,0x02,0}, {0x0a04,0x00,0}, {0x0ae4,0x00,0},
        {0x0ae8,0x7f,0}, {0x0aec,0x7f,0}, {0x0a18,0x3e,0}, {0x0a1c,0x41,0},
        {0x0a20,0x41,0}, {0x0a24,0x7f,0}, {0x0a28,0x00,0}, {0x0a2c,0x00,0},
        {0x0a64,0x01,0}, {0x0a44,0xb2,0}, {0x0b10,0x35,0}, {0x0abc,0xd0,0},
        {0x0a54,0x00,0}, {0x0a40,0x00,0}, {0x0a60,0xa8,0}, {0x0a84,0x00,0},
        {0x0a90,0x02,0},
    };
    wr32(phy, 0x1000, 1);
    IODelay(2);
    for (const Setting &v : settings) {
        wr32(phy, v.offset, v.value);
        if (v.delayUs) IODelay(v.delayUs);
    }
    wr32(phy, 0x1014, 0x2a);
    wr32(phy, 0x1000, 0x0e);
    IOSleep(4);
}

static void configureWriter(unsigned phyId, bool cphy, unsigned stride, unsigned h, bool initial, bool pllOk) {
    wr32(gLiveCsid.va, 0x0cu, 0x11u);
    wr32(gLiveCsid.va, 0x10u, 0x05u);
    (void)waitBits(gLiveCsid.va, 0x7cu, 1u, 1u, 10000);
    wr32(gLiveCsid.va, 0x80u, 0xffffffffu); // TOP_IRQ_MASK
    wr32(gLiveCsid.va, 0x90u, 0xffffffffu); // BUF_DONE_IRQ_MASK
    wr32(gLiveCsid.va, 0xa0u, 0xffffffffu); // RX_IRQ_MASK
    wr32(gLiveCsid.va, 0xf0u, 0xffffffffu); // RDI0_IRQ_MASK
    wr32(gLiveCsid.va, 0x84u, 0xffffffffu);
    wr32(gLiveCsid.va, 0x94u, 0xffffffffu);
    wr32(gLiveCsid.va, 0xa4u, 0xffffffffu);
    wr32(gLiveCsid.va, 0xf4u, 0xffffffffu);
    wr32(gLiveCsid.va, 0x14u, 1u);
    const uint32_t rxCfg = ((phyId + 1u) << 20) |
        (cphy ? ((1u << 24) | 0x2102u) : 0x32103u);
    wr32(gLiveCsid.va, 0x200u, rxCfg);
    if (cphy && initial) IOLog("[fuxi-cam] IMX800 cphy rxCfg=%x lanes=%x reset=%x pll=%u\n",
                    rd32(gLiveCsid.va, 0x200), rd32(gLivePhy.va, 0x1014),
                    rd32(gLivePhy.va, 0x1000), (unsigned)pllOk);
    wr32(gLiveCsid.va, 0x204u, 1u);
    wr32(gLiveCsid.va, 0x500u, (1u << 6) | (1u << 8) | (0xfu << 12) | (0x2bu << 16));
    wr32(gLiveCsid.va, 0x510u, 0x85e0u);
    wr32(gLiveCsid.va, 0x548u, 1u);
    wr32(gLiveCsid.va, 0x54cu, 0u);
    wr32(gLiveCsid.va, 0x504u, 0u);
    wr32(gLiveCsid.va, 0x500u, (1u << 6) | (1u << 8) | (0xfu << 12) | (0x2bu << 16) | (1u << 31));
    // CSID Lite 780 RDI0 ERR_RECOVERY_CFG0: enable recovery, mode 0x8.
    wr32(gLiveCsid.va, 0x514u, 0x9u);
    wr32(gLiveCsid.va, 0x504u, 1u);
    wr32(gLiveVfe.va, 0x208u, 0x7FFFFFFu);
    wr32(gLiveVfe.va, 0x2dcu, 0x0u);
    wr32(gLiveVfe.va, 0x404u, static_cast<uint32_t>(gCamDmaPa >> 8));
    wr32(gLiveVfe.va, 0x408u, (stride * h) >> 8);
    wr32(gLiveVfe.va, 0x40cu, 0xFFFFu);
    wr32(gLiveVfe.va, 0x414u, 0xFFFFu);
    wr32(gLiveVfe.va, 0x418u, 0x0u);
    wr32(gLiveVfe.va, 0x430u, 0x0u);
    wr32(gLiveVfe.va, 0x434u, 0x1u);
    wr32(gLiveVfe.va, 0x438u, 0x0u);
    wr32(gLiveVfe.va, 0x43cu, 0x1u);
    wr32(gLiveVfe.va, 0x460u, 0x1u);
    wr32(gLiveVfe.va, 0x464u, 0xFFFFFFFFu);
    wr32(gLiveVfe.va, 0x400u, 0x10001u);
    wr32(gLiveCsid.va, 0x18u, (1u << 4) | (1u << 20));

}

static void liveStreamLoop(void *, wait_result_t) {
    unsigned tick = 0, done = 0, rup = 0, maxGapUs = 0;
    const uint64_t start = mach_absolute_time();
    uint64_t previous = start, lastAec = 0, lastReport = 0, lastDone = 0;
    unsigned topSeen=0, rxSeen=0, rdiSeen=0, bufSeen=0, sof=0, eof=0, drops=0;
    bool stalled=false;
    uint64_t lastRecovery=0;
    unsigned retries=0;
    while (__atomic_load_n(&gStreamActive, __ATOMIC_ACQUIRE)) {
        const uintptr_t c = gLiveCsid.va;
        const unsigned top = rd32(c, 0x7c), rx = rd32(c, 0x9c);
        const unsigned buf = rd32(c, 0x8c), rdi = rd32(c, 0xec);
        uint64_t elapsed = 0, gap = 0;
        const uint64_t now = mach_absolute_time();
        absolutetime_to_nanoseconds(now - start, &elapsed);
        absolutetime_to_nanoseconds(now - previous, &gap);
        previous = now;
        if (gap/1000 > maxGapUs) maxGapUs = (unsigned)(gap/1000);
        wr32(c, 0x84, top);
        wr32(c, 0xa4, rx);
        wr32(c, 0x94, buf);
        wr32(c, 0xf4, rdi);
        if (rdi & (1u << 23)) ++rup;
        // CSID Lite 780 BUF_DONE[1] signals RDI0. Requeue before any slow I2C work.
        topSeen |= top; rxSeen |= rx; rdiSeen |= rdi; bufSeen |= buf;
        sof += !!(rdi & (1u<<12)); eof += !!(rdi & (1u<<9));
        drops += !!(rdi & (1u<<8));
        if (buf & 2u) { ++done; lastDone=elapsed; stalled=false; }
        if (!stalled && elapsed-lastDone > 150000000ULL) {
            stalled=true;
            IOLog("[fuxi-cam] stall done=%u rup=%u top=%x rx=%x rdi=%x buf=%x wm=%x addr=%x cfg=%x ctrl=%x\n",
                    done,rup,topSeen,rxSeen,rdiSeen,bufSeen,rd32(gLiveVfe.va,0x400),rd32(gLiveVfe.va,0x404),
                    rd32(c,0x500),rd32(c,0x504));
        }
        // Refresh even if a completion is lost, so the writer cannot starve.
        // Input continues after CCIF/overflow but the writer stops acknowledging RUP.
        // Quiesce IMX800 before replaying the normal CSID/VFE start sequence.
        if (stalled && gActiveSensor == 0 && retries < 3 &&
            (!lastRecovery || elapsed-lastRecovery >= 1000000000ULL)) {
            const Sensor &s = kSensors[0];
            Bus b = {s.sda, s.scl, 0};
            ++retries;
            lastRecovery=elapsed;
            if (write16(b,s.slave,0x0100,0)) {
                IOSleep(40);
                if (!__atomic_load_n(&gStreamActive,__ATOMIC_ACQUIRE)) break;
                wr32(gLiveVfe.va,0x400u,0u);
                configureWriter(2,true,gActiveStride,gActiveH,false,false);
                bool ok=write16(b,s.slave,0x0100,1);
                IOLog("[fuxi-cam] recover done=%u attempt=%u stream=%u\n",done,retries,(unsigned)ok);
                lastDone=elapsed;
                stalled=false;
                continue;
            }
        }
        if (buf & 2u) retries=0;
        if ((buf & 2u) || !(tick % 4)) {
            wr32(gLiveVfe.va, 0x404u, static_cast<uint32_t>(gCamDmaPa >> 8));
            wr32(c, 0x18u, (1u << 4) | (1u << 20));
        }
        wr32(c, 0x14, 1);
        if (done && elapsed-lastAec >= 128000000ULL) {
            lastAec = elapsed;
            aecStep();
        }
        if (tick < 4 || elapsed-lastReport >= 500000000ULL) {
            lastReport = elapsed;
            IOLog("[fuxi-cam] events tick=%u top=%x rx=%x buf=%x rdi=%x vfe=%x done=%u rup=%u exp=%x gain=%x ms=%u gap_us=%u\n",
                  tick, top, rx, buf, rdi, rd32(gLiveVfe.va, 0x220u), done, rup, gAecExp, gAecGain,
                  (unsigned)(elapsed/1000000),maxGapUs);
            IOLog("[fuxi-cam] window top=%x rx=%x rdi=%x buf=%x sof=%u eof=%u dropSOF=%u\n",
                  topSeen,rxSeen,rdiSeen,bufSeen,sof,eof,drops);
            topSeen=rxSeen=rdiSeen=bufSeen=sof=eof=drops=0;
            maxGapUs=0;
        }
        ++tick;
        IOSleep(3);
    }
    __atomic_store_n(&gWorkerRunning, 0, __ATOMIC_RELEASE);
    thread_terminate(current_thread());
}

void testOv13b10Stream(Bus &b, uintptr_t gcc, uintptr_t camcc) {
    // Enable CSIPHY analog power rails: csi-vdd-0p9 (ldoe1 880mV) & csi-vdd-1p2 (ldoe3 1200mV)
    (void)fuxi_cam_rail("ldoe1", 880, kHpm, 1);
    (void)fuxi_cam_rail("ldoe3", 1200, kHpm, 1);
    IOSleep(2);
    Region phy, csid, vfe;
    if (!mapRegion(0x0ace4000ULL, 0x2000, phy) || !mapRegion(0x0acca000ULL, 0x2000, csid) ||
        !mapRegion(0x0accb000ULL, 0x1800, vfe)) {
        unmapRegion(vfe); unmapRegion(csid); unmapRegion(phy);
        return;
    }
    const bool pllOk = enableCamPll0(camcc);
    // Enable CAMCC clocks for CSIPHY0 + CSID-Lite0 / VFE-Lite0 + CAMNOC AXI
    setRcgCfg(camcc, 0x10148u, 0u);                                // slow_ahb XO
    setRcgCfg(camcc, 0x15980u, pllOk ? 0x202u : 0u);               // csi0phytimer 200 MHz
    setRcgCfg(camcc, 0x11290u, pllOk ? 0x105u : 0u);               // cphy_rx 400 MHz
    setRcgCfg(camcc, 0x1313cu, pllOk ? 0x105u : 0u);               // ife_lite_csid 400 MHz
    setRcgCfg(camcc, 0x13000u, pllOk ? 0x105u : 0u);               // ife_lite 400 MHz
    branchOn(gcc, 0x2010u);    // gcc_camera_hf_axi_clk
    branchOn(camcc, 0x13f0cu); // cam_cc_camnoc_axi_clk
    branchOn(camcc, 0x13c90u); // cpas_ahb
    branchOn(camcc, 0x15aacu); // csi0phytimer_clk
    branchOn(camcc, 0x15ab0u); // csiphy0_clk
    branchOn(camcc, 0x13278u); // ife_lite_ahb
    branchOn(camcc, 0x13274u); // ife_lite_cphy_rx
    branchOn(camcc, 0x13268u); // ife_lite_csid
    branchOn(camcc, 0x1312cu); // ife_lite
    branchOn(camcc, 0x13138u); // cpas_ife_lite

    // Power up SM8550 CSIPHY0 (regs->offset = 0x1000: CTRL5/6/7/0) then load lane_regs_sm8550
    // At 400 MHz timer clock, settle_cnt = 0x3e (~155 ns, MIPI D-PHY spec)
    wr32(phy.va, 0x1014u, 0xd5u); // COMMON_CTRL5: CLK_ENABLE | 4 data lanes
    wr32(phy.va, 0x1018u, 0x01u); // COMMON_CTRL6: COMMON_PWRDN_B
    wr32(phy.va, 0x101cu, 0x02u); // COMMON_CTRL7
    wr32(phy.va, 0x1000u, 0x00u); // COMMON_CTRL0
    for (const PhyReg &r : kCsiphySm8550) {
        uint8_t v = r.val;
        if (r.flag == 1) v = pllOk ? 0x14u : 0x03u;
        else if (r.flag == 2) v = 0x00u;
        wr32(phy.va, r.reg, v);
    }

    // Reset and configure CSID-Lite0 (phy_sel=0+1=1 for CSIPHY0, 4 lanes 0..3, RAW10 DT=0x2B, RDI0)
    wr32(csid.va, 0x0cu, 0x11u); // RST_CFG: mode=1, loc=1
    wr32(csid.va, 0x10u, 0x05u); // RST_CMD: HW_RST | IRQ_RST
    const bool rstOk = waitBits(csid.va, 0x7cu, 1u, 1u, 10000);
    wr32(csid.va, 0x84u, 0xffffffffu); // TOP_IRQ_CLEAR
    wr32(csid.va, 0xa4u, 0xffffffffu); // RX_IRQ_CLEAR
    wr32(csid.va, 0xf4u, 0xffffffffu); // RDI0_IRQ_CLEAR
    wr32(csid.va, 0xa0u, 0xffffffffu); // RX_IRQ_MASK
    wr32(csid.va, 0xf0u, 0xffffffffu); // RDI0_IRQ_MASK
    wr32(csid.va, 0x14u, 1u);          // IRQ_CMD_CLEAR
    wr32(csid.va, 0x200u, (3u << 0) | (0u << 4) | (1u << 8) | (2u << 12) | (3u << 16) | (1u << 20)); // RX_CFG0
    wr32(csid.va, 0x204u, 1u);                     // RX_CFG1: ECC enable
    wr32(csid.va, 0x500u, (1u << 6) | (1u << 8) | (0xfu << 12) | (0x2bu << 16)); // RDI0_CFG0: PAYLOAD_ONLY, DT=0x2B
    wr32(csid.va, 0x510u, 0x85e0u);                // RDI0_CFG1: MIPI|PIX_STORE|DROP|CROP
    wr32(csid.va, 0x548u, 1u);                     // RDI0_IRQ_SUBSAMPLE_PATTERN
    wr32(csid.va, 0x54cu, 0u);                     // RDI0_IRQ_SUBSAMPLE_PERIOD
    wr32(csid.va, 0x504u, 0u);                     // RDI0_CTRL: 0 first
    wr32(csid.va, 0x500u, (1u << 6) | (1u << 8) | (0xfu << 12) | (0x2bu << 16) | (1u << 31)); // RDI0_CFG0: EN
    wr32(csid.va, 0x504u, 1u);                     // RDI0_CTRL: START
    wr32(csid.va, 0x18u, (1u << 4) | (1u << 20));  // RUP_AUP_CMD RDI0
    wr32(csid.va, 0x84u, 0xffffffffu);
    wr32(csid.va, 0xa4u, 0xffffffffu);
    wr32(csid.va, 0xf4u, 0xffffffffu);
    wr32(csid.va, 0x14u, 1u);

    // Allocate persistent 16 MiB physically contiguous DMA buffer for VFE-Lite0 RDI0 WM0 (up to 4K RAW10)
    if (!gStreamLock) gStreamLock = IOLockAlloc();
    if (!gCamDmaBuf) {
        gCamDmaBuf = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
            kernel_task, kIODirectionInOut | kIOMemoryPhysicallyContiguous, kCamDmaBytes, 0xFFFFFFFFFFULL);
        if (gCamDmaBuf) {
            gCamDmaBuf->prepare();
            gCamDmaPa = gCamDmaBuf->getPhysicalAddress();
        }
    }
    uint64_t dmaPa = gCamDmaPa;
    uint8_t *dmaVa = gCamDmaBuf ? static_cast<uint8_t *>(gCamDmaBuf->getBytesNoCopy()) : nullptr;
    if (dmaVa) memset(dmaVa, 0xA5, 4u * 1024u * 1024u);
    uint32_t vfeVer = rd32(vfe.va, 0x0u);
    auto smmuRd = [](void *ctx, unsigned o) -> uint32_t { return rd32(reinterpret_cast<uintptr_t>(ctx), o); };
    auto smmuWr = [](void *ctx, unsigned o, uint32_t v) { wr32(reinterpret_cast<uintptr_t>(ctx), o, v); };
    bool smmuOk = false;
    Region smmu{};
    if (dmaPa && mapRegion(TB_APPS_SMMU_BASE, TB_APPS_SMMU_SIZE, smmu)) {
        AppsSmmuLock smmuLock;
        struct smmu_io io = {reinterpret_cast<void *>(smmu.va), smmuRd, smmuWr};
        static const uint16_t kCamSids[2] = {0x800u, 0x820u};
        smmuOk = true;
        for (uint16_t sid : kCamSids) {
            struct smmu_plan plan = smmu_plan_bypass(&io, sid, dmaPa, kCamDmaBytes);
            if (plan.error || smmu_configure_bypass(&io, &plan, sid)) smmuOk = false;
        }
        unmapRegion(smmu);
    }
    if (dmaPa && smmuOk) {
        // VFE-Lite0 (VFE_780): BUS_REG_BASE = 0x200, RDI0 WM = 0 (WM regs at 0x400)
        wr32(vfe.va, 0x208u, 0x7FFFFFFu);                     // VFE_BUS_WM_CGC_OVERRIDE
        wr32(vfe.va, 0x2dcu, 0x0u);                           // VFE_BUS_WM_TEST_BUS_CTRL
        wr32(vfe.va, 0x404u, static_cast<uint32_t>(dmaPa >> 8)); // VFE_BUS_WM_IMAGE_ADDR(0)
        wr32(vfe.va, 0x408u, (2640u * 1560u) >> 8);           // VFE_BUS_WM_FRAME_INCR(0)
        wr32(vfe.va, 0x40cu, 0xFFFFu);                        // VFE_BUS_WM_IMAGE_CFG_0(0)
        wr32(vfe.va, 0x414u, 0xFFFFu);                        // VFE_BUS_WM_IMAGE_CFG_2(0)
        wr32(vfe.va, 0x418u, 0x0u);                           // VFE_BUS_WM_PACKER_CFG(0)
        wr32(vfe.va, 0x430u, 0x0u);                           // VFE_BUS_WM_IRQ_SUBSAMPLE_PERIOD(0)
        wr32(vfe.va, 0x434u, 0x1u);                           // VFE_BUS_WM_IRQ_SUBSAMPLE_PATTERN(0)
        wr32(vfe.va, 0x438u, 0x0u);                           // VFE_BUS_WM_FRAMEDROP_PERIOD(0)
        wr32(vfe.va, 0x43cu, 0x1u);                           // VFE_BUS_WM_FRAMEDROP_PATTERN(0)
        wr32(vfe.va, 0x460u, 0x1u);                           // VFE_BUS_WM_MMU_PREFETCH_CFG(0)
        wr32(vfe.va, 0x464u, 0xFFFFFFFFu);                    // VFE_BUS_WM_MMU_PREFETCH_MAX_OFFSET(0)
        wr32(vfe.va, 0x400u, 0x10001u);                       // VFE_BUS_WM_CFG(0): EN | MODE
        wr32(csid.va, 0x18u, (1u << 4) | (1u << 20));         // RUP_AUP_CMD RDI0
    }

    // Program OV13B10 (soft reset -> common 1120Mbps 4-lane -> 2104x1560 -> stream ON)
    (void)write16(b, 0x36, 0x0103, 0x01);
    IOSleep(5);
    unsigned wrOk = 0;
    for (const Ov13Reg &r : kOv13Common) if (write16(b, 0x36, r.reg, r.val)) ++wrOk;
    for (const Ov13Reg &r : kOv13Mode2104) if (write16(b, 0x36, r.reg, r.val)) ++wrOk;
    const bool onOk = write16(b, 0x36, 0x0100, 0x01);
    uint8_t st0100 = 0;
    (void)read16(b, 0x36, 0x0100, &st0100, 1);

    // Poll CSID-Lite0 RX & RDI0 IRQ status for 250ms to detect live MIPI SOF/EOF frames
    uint32_t rxSeen = 0, rdi0Seen = 0, phySt = 0;
    for (int i = 0; i < 50; ++i) {
        rxSeen |= rd32(csid.va, 0x9cu);
        rdi0Seen |= rd32(csid.va, 0xecu);
        phySt |= rd32(phy.va, 0x10b0u);
        IOSleep(5);
    }
    (void)write16(b, 0x36, 0x0100, 0x00);
    wr32(vfe.va, 0x400u, 0u);
    uint32_t dmaChanged = 0, w0 = 0, w1 = 0;
    if (dmaVa) {
        for (uint32_t i = 0; i < 4096; ++i) if (dmaVa[i] != 0xA5) ++dmaChanged;
        w0 = *reinterpret_cast<uint32_t *>(dmaVa);
        w1 = *reinterpret_cast<uint32_t *>(dmaVa + 1024);
    }
    IOLog("[fuxi-cam] ov13b10 mipi: pll=%d wr=%u/168 on=%d(0x%x) rst=%d csidv=0x%x vfev=0x%x physt=0x%x rx=0x%x rdi0=0x%x dma=%u/4096 pa=0x%llx w0=0x%x w1=0x%x\n",
          pllOk ? 1 : 0, wrOk, onOk ? 1 : 0, st0100, rstOk ? 1 : 0, rd32(csid.va, 0x0u), vfeVer, phySt, rxSeen, rdi0Seen,
          dmaChanged, dmaPa, w0, w1);
    unmapRegion(vfe);
    unmapRegion(csid);
    unmapRegion(phy);
}

void probeOne(const Sensor &s, uintptr_t gcc, uintptr_t camcc) {
    const uint32_t saved[6] = {ctlOf(s.mclk), ctlOf(s.reset), ctlOf(s.sda), ctlOf(s.scl),
                               s.avdd != kNone ? ctlOf(s.avdd) : 0, s.avdd2 != kNone ? ctlOf(s.avdd2) : 0};
    int rc[6] = {9, 9, 9, 9, 9, 9};
    pinOut(s.reset, false);
    IOSleep(1);
    bool railsOk = true;
    for (unsigned i = 0; i < s.rails && railsOk; ++i) {
        IOLog("[fuxi-cam] %s rail %s %u mV\n", s.name, s.rail[i].name, s.rail[i].mv);
        IOSleep(30);   // let the line reach the host before the vote, so a reset shows which rail did it
        rc[i] = fuxi_cam_rail(s.rail[i].name, s.rail[i].mv, s.rail[i].mode, 1);
        railsOk = rc[i] == 0;
        IOSleep(2);
    }
    if (railsOk) {
        if (s.avdd != kNone) pinOut(s.avdd, true);
        if (s.avdd2 != kNone) pinOut(s.avdd2, true);
        IOSleep(2);
    }
    const bool clk = railsOk && branchOn(gcc, kGccCamAhb) && branchOn(gcc, kGccCamXo) && branchOn(camcc, kGdscClk);
    bool gdsc = false, mclk = false;
    uint32_t gdscFound = 0;
    if (clk) {
        gdscFound = rd32(camcc, kTitanGdscr);
        wr32(camcc, kTitanGdscr, gdscFound & ~1u);
        gdsc = waitBits(camcc, kTitanGdscr + 4, 1u << 16, 1u << 16, 100000);
        if (gdsc) wr32(camcc, kTitanGdscr, rd32(camcc, kTitanGdscr) | (1u << 11));
    }
    const uint32_t cfg = gdsc ? rd32(camcc, s.mclkRcg + 4) : 0;
    if (gdsc) {
        wr32(camcc, s.mclkRcg + 4, (cfg & ~0x371fu) | 1u);   // XO 19.2 MHz, divider 1
        wr32(camcc, s.mclkRcg, rd32(camcc, s.mclkRcg) | 1u);
        mclk = waitBits(camcc, s.mclkRcg, 1u, 0, 10000);
        if (mclk) {wr32(camcc, s.mclkCbcr, rd32(camcc, s.mclkCbcr) | 1u); mclk = waitBits(camcc, s.mclkCbcr, 1u << 31, 0, 10000);}
        wr32(gTlmm, s.mclk * 0x1000u, pinCtl(saved[0], 1, s.mclkMa, 0, false));
        IOSleep(4);
        pinOut(s.reset, true);
        IOSleep(20);
    }
    // Identify: the documented slave, then its chip ID register.
    Bus b = {s.sda, s.scl, 0};
    wr32(gTlmm, s.sda * 0x1000u + 4, 0);
    wr32(gTlmm, s.scl * 0x1000u + 4, 0);
    line(s.sda, true); line(s.scl, true); IODelay(50);
    const bool busIdle = mclk && idle(b);
    bool aonWoken = false;
    bool hit = busIdle && ack(b, s.slave);
    if (busIdle && !hit && s.aon && ack(b, s.aon)) {   // OV32C sits behind its always-on core until woken
        aonWoken = write16(b, s.aon, 0x1000, 0x00) && write16(b, s.aon, 0x1001, 0x04);
        IOSleep(5);
        hit = ack(b, s.slave);
    }
    uint8_t id[3] = {0, 0, 0};
    const bool idOk = hit && read16(b, s.slave, s.idReg, id, s.idBytes);
    char acks[48] = "";
    if (busIdle && !hit) {   // nothing at the documented address: list who answers (bounded, one line)
        unsigned at = 0;
        for (unsigned a = 0x08; a <= 0x77 && at + 6 < sizeof acks; ++a)
            if ((a < 0x50 || a > 0x5f) && ack(b, (uint8_t)a)) at += (unsigned)snprintf(acks + at, sizeof acks - at, " %02x", a);
    }
    IOLog("[fuxi-cam] %s rails %d%d%d%d%d%d clk %d gdsc %d(%x) mclk %d idle %d aon %d slave %02x ack %d id %d=%02x%02x%02x stuck %u%s%s\n",
          s.name, rc[0], rc[1], rc[2], rc[3], rc[4], rc[5], clk, gdsc, gdscFound, mclk, busIdle, aonWoken, s.slave, hit, idOk,
          id[0], id[1], id[2], b.stuck, acks[0] ? " acks" : "", acks);
    if (idOk && s.slave == 0x36) testOv13b10Stream(b, gcc, camcc);
    // Power down in reverse; the titan GDSC goes back to how it was found.
    pinOut(s.reset, false);
    IOSleep(1);
    if (mclk) wr32(camcc, s.mclkCbcr, rd32(camcc, s.mclkCbcr) & ~1u);
    if (gdsc) {wr32(camcc, s.mclkRcg + 4, cfg); wr32(camcc, s.mclkRcg, rd32(camcc, s.mclkRcg) | 1u);}
    if (gdsc && (gdscFound & 1u)) wr32(camcc, kTitanGdscr, rd32(camcc, kTitanGdscr) | 1u);
    if (s.avdd2 != kNone) pinOut(s.avdd2, false);
    if (s.avdd != kNone) pinOut(s.avdd, false);
    for (int i = (int)s.rails - 1; i >= 0; --i)
        if (rc[i] == 0 && !s.rail[i].shared) {fuxi_cam_rail(s.rail[i].name, 0, 0, 0); IOSleep(2);}
    wr32(gTlmm, s.mclk * 0x1000u, saved[0]);
    wr32(gTlmm, s.reset * 0x1000u, saved[1]);
    wr32(gTlmm, s.sda * 0x1000u, saved[2]);
    wr32(gTlmm, s.scl * 0x1000u, saved[3]);
    if (s.avdd != kNone) wr32(gTlmm, s.avdd * 0x1000u, saved[4]);
    if (s.avdd2 != kNone) wr32(gTlmm, s.avdd2 * 0x1000u, saved[5]);
}

void probeThread(void *, wait_result_t) {
    IOSleep(30000);   // after boot settles; the hardware watchdog brings the phone back to fastboot if a step hangs
    Region gcc, tlmm, camcc;
    if (!mapRegion(kGccWindow, 0x4000, gcc) || !mapRegion(kTlmmBase, 0x100000, tlmm) || !mapRegion(kCamCcBase, 0x20000, camcc)) {
        IOLog("[fuxi-cam] map failed\n");
    } else {
        gTlmm = tlmm.va;
        for (const Sensor &s : kSensors) probeOne(s, gcc.va, camcc.va);
        IOLog("[fuxi-cam] done\n");
    }
    unmapRegion(camcc); unmapRegion(tlmm); unmapRegion(gcc);
    thread_terminate(current_thread());
}
}   // namespace

extern "C" void fuxi_cam_sensor_probe(void) {
    unsigned disable = 0;
    if (PE_parse_boot_argn("no-cam-probe", &disable, sizeof disable) && disable) return;
    thread_t th = nullptr;
    if (kernel_thread_start(probeThread, nullptr, &th) == KERN_SUCCESS) thread_deallocate(th);
}

extern "C" IOBufferMemoryDescriptor *fuxi_cam_get_dma_buf(void) {
    return gCamDmaBuf;
}

static int stopStreamLocked() {
    __atomic_store_n(&gStreamActive, 0, __ATOMIC_RELEASE);
    // Never unmap MMIO during a pending sensor transaction.
    while (__atomic_load_n(&gWorkerRunning, __ATOMIC_ACQUIRE)) IOSleep(1);
    if (gLiveVfe.va) wr32(gLiveVfe.va, 0x400u, 0u);
    if (gLiveTlmm.va && gActiveSensor < 4) {
        gTlmm = gLiveTlmm.va;
        const Sensor &s = kSensors[gActiveSensor];
        Bus b = {s.sda, s.scl, 0};
        (void)write16(b, s.slave, 0x0100, 0x00);
        pinOut(s.reset, false);
        if (s.avdd != kNone) pinOut(s.avdd, false);
        if (s.avdd2 != kNone) pinOut(s.avdd2, false);
    }
    gActiveSensor = 0xffffffffu;
    gActiveMode = 0xffffffffu;
    unmapRegion(gLiveVfe); unmapRegion(gLiveCsid); unmapRegion(gLivePhy);
    unmapRegion(gLiveCamcc); unmapRegion(gLiveTlmm); unmapRegion(gLiveGcc);
    IOLog("[fuxi-cam] live stream stopped\n");
    return 0;
}

extern "C" int fuxi_cam_stream_stop(void) {
    if (!gStreamLock) return 0;
    StreamGuard guard;
    return gStreamActive ? stopStreamLocked() : 0;
}

extern "C" int fuxi_cam_stream_start(uint32_t sensorId, uint32_t modeId,
                                     uint32_t *outW, uint32_t *outH, uint32_t *outStride) {
    if (!gStreamLock || !gCamDmaBuf || !gCamDmaPa) return -1;
    StreamGuard guard;
    if (sensorId >= 4) sensorId = 2; // default OV13B10
    static const uint32_t kPhyIdx[4] = {2u, 4u, 0u, 1u}; // 0=IMX800->PHY2, 1=OV32C->PHY4, 2=OV13B10->PHY0, 3=S5K3K1->PHY1
    uint32_t w = 2104u, h = 1560u, stride = 2640u;
    if (sensorId == 0) { w = 4384u; h = 2464u; stride = 5488u; }
    else if (sensorId == 1) { w = 3264u; h = 1836u; stride = 4080u; }
    else if (sensorId == 2) {
        if (modeId == 1) { w = 2000u; h = 1500u; stride = 2512u; }
        else if (modeId == 2) { w = 4000u; h = 2252u; stride = 5008u; }
    } else if (sensorId == 3) { w = 3648u; h = 2052u; stride = 4560u; }
    if (outW) *outW = w;
    if (outH) *outH = h;
    if (outStride) *outStride = stride;

    if (gStreamActive && gActiveSensor == sensorId && gActiveMode == modeId) return 0;
    if (gStreamActive) stopStreamLocked();

    const uint32_t phyId = kPhyIdx[sensorId];
    const uint64_t phyPa = 0x0ace4000ULL + (uint64_t)phyId * 0x2000ULL;
    if (!mapRegion(kGccWindow, 0x4000, gLiveGcc) || !mapRegion(kTlmmBase, 0x100000, gLiveTlmm) ||
        !mapRegion(kCamCcBase, 0x20000, gLiveCamcc) || !mapRegion(phyPa, 0x2000, gLivePhy) ||
        !mapRegion(0x0acca000ULL, 0x2000, gLiveCsid) || !mapRegion(0x0accb000ULL, 0x1800, gLiveVfe)) {
        unmapRegion(gLiveVfe); unmapRegion(gLiveCsid); unmapRegion(gLivePhy);
        unmapRegion(gLiveCamcc); unmapRegion(gLiveTlmm); unmapRegion(gLiveGcc);
        return -2;
    }
    gTlmm = gLiveTlmm.va;
    const Sensor &s = kSensors[sensorId];
    pinOut(s.reset, false);
    IOSleep(1);
    for (unsigned i = 0; i < s.rails; ++i) {
        (void)fuxi_cam_rail(s.rail[i].name, s.rail[i].mv, s.rail[i].mode, 1);
        IOSleep(2);
    }
    (void)fuxi_cam_rail("ldoe1", 880, kHpm, 1);
    (void)fuxi_cam_rail("ldoe3", 1200, kHpm, 1);
    if (s.avdd != kNone) pinOut(s.avdd, true);
    if (s.avdd2 != kNone) pinOut(s.avdd2, true);
    IOSleep(2);
    (void)branchOn(gLiveGcc.va, kGccCamAhb);
    (void)branchOn(gLiveGcc.va, kGccCamXo);
    (void)branchOn(gLiveGcc.va, 0x2010u);
    (void)branchOn(gLiveCamcc.va, kGdscClk);
    wr32(gLiveCamcc.va, kTitanGdscr, rd32(gLiveCamcc.va, kTitanGdscr) & ~1u);
    (void)waitBits(gLiveCamcc.va, kTitanGdscr + 4, 1u << 16, 1u << 16, 100000);
    wr32(gLiveCamcc.va, kTitanGdscr, rd32(gLiveCamcc.va, kTitanGdscr) | (1u << 11));
    const uint32_t cfg = rd32(gLiveCamcc.va, s.mclkRcg + 4);
    wr32(gLiveCamcc.va, s.mclkRcg + 4, (cfg & ~0x371fu) | 1u);
    wr32(gLiveCamcc.va, s.mclkRcg, rd32(gLiveCamcc.va, s.mclkRcg) | 1u);
    (void)waitBits(gLiveCamcc.va, s.mclkRcg, 1u, 0, 10000);
    wr32(gLiveCamcc.va, s.mclkCbcr, rd32(gLiveCamcc.va, s.mclkCbcr) | 1u);
    wr32(gTlmm, s.mclk * 0x1000u, pinCtl(ctlOf(s.mclk), 1, s.mclkMa, 0, false));
    IOSleep(4);
    pinOut(s.reset, true);
    IOSleep(20);
    Bus b = {s.sda, s.scl, 0};
    wr32(gTlmm, s.sda * 0x1000u + 4, 0);
    wr32(gTlmm, s.scl * 0x1000u + 4, 0);
    line(s.sda, true); line(s.scl, true); IODelay(50);
    if (s.aon && !ack(b, s.slave) && ack(b, s.aon)) {
        (void)write16(b, s.aon, 0x1000, 0x00);
        (void)write16(b, s.aon, 0x1001, 0x04);
        IOSleep(5);
    }
    const bool pllOk = enableCamPll0(gLiveCamcc.va);
    // Exact SM8550 camcc offsets for CSIPHY 0, 1, 2, 4 (from mainline camcc-sm8550.c)
    static const uint32_t kPhyTimerRcg[5]  = {0x15980u, 0x15ab8u, 0x15becu, 0x15d20u, 0x15e54u};
    static const uint32_t kPhyTimerCbcr[5] = {0x15aacu, 0x15be4u, 0x15d18u, 0x15e4cu, 0x15f80u};
    static const uint32_t kPhyClkCbcr[5]   = {0x15ab0u, 0x15be8u, 0x15d1cu, 0x15e50u, 0x15f84u};
    setRcgCfg(gLiveCamcc.va, 0x10148u, 0u);
    setRcgCfg(gLiveCamcc.va, 0x13de0u, pllOk ? 0x105u : 0u); // camnoc_axi 400 MHz (was 19.2 MHz XO!)
    setRcgCfg(gLiveCamcc.va, kPhyTimerRcg[phyId], pllOk ? 0x202u : 0u);
    setRcgCfg(gLiveCamcc.va, 0x11290u, pllOk ? 0x105u : 0u);
    setRcgCfg(gLiveCamcc.va, 0x1313cu, pllOk ? 0x105u : 0u);
    setRcgCfg(gLiveCamcc.va, 0x13000u, pllOk ? 0x105u : 0u);
    branchOn(gLiveCamcc.va, 0x13f0cu);
    branchOn(gLiveCamcc.va, 0x13c90u);
    branchOn(gLiveCamcc.va, kPhyTimerCbcr[phyId]);
    branchOn(gLiveCamcc.va, kPhyClkCbcr[phyId]);
    branchOn(gLiveCamcc.va, 0x13278u);
    branchOn(gLiveCamcc.va, 0x13274u);
    branchOn(gLiveCamcc.va, 0x13268u);
    branchOn(gLiveCamcc.va, 0x1312cu);
    branchOn(gLiveCamcc.va, 0x13138u);
    const bool cphy = sensorId == 0;
    if (cphy) {
        setupImx800Phy(gLivePhy.va);
    } else {
        wr32(gLivePhy.va, 0x1014u, 0xd5u);
        wr32(gLivePhy.va, 0x1018u, 0x01u);
        wr32(gLivePhy.va, 0x101cu, 0x02u);
        wr32(gLivePhy.va, 0x1000u, 0x00u);
        const uint8_t settle = (sensorId == 1) ? 0x0eu : 0x14u;
        for (const PhyReg &r : kCsiphySm8550) {
            uint8_t v = r.val;
            if (r.flag == 1) v = pllOk ? settle : 0x03u;
            else if (r.flag == 2) v = 0x00u;
            wr32(gLivePhy.va, r.reg, v);
        }
    }
    configureWriter(phyId, cphy, stride, h, true, pllOk);

    unsigned wrOk = 0;
    if (sensorId == 0) {
        wrOk += applyRegs(b, s.slave, kImx800Init, sizeof(kImx800Init)/sizeof(CamReg16));
        if (modeId == 1) wrOk += applyRegs(b, s.slave, kImx800Mode3, sizeof(kImx800Mode3)/sizeof(CamReg16));
        else wrOk += applyRegs(b, s.slave, kImx800Mode2, sizeof(kImx800Mode2)/sizeof(CamReg16));
        (void)imx800Exposure508(b, s.slave, 0x0600u, 0x0400u, true);
        (void)write16(b, s.slave, 0x0100, 0x01);
    } else if (sensorId == 1) {
        wrOk += applyRegs(b, s.slave, kOv32cInit, sizeof(kOv32cInit)/sizeof(CamReg16));
        wrOk += applyRegs(b, s.slave, kOv32cMode2, sizeof(kOv32cMode2)/sizeof(CamReg16));
        // Keep kOv32cMode2's valid initial exposure (0x0520 <= VTS 0x0a36); aecStep() adjusts dynamically
        (void)write16(b, s.slave, 0x0100, 0x01);
    } else if (sensorId == 2) {
        if (modeId == 0) {
            (void)write16(b, 0x36, 0x0103, 0x01);
            IOSleep(5);
            for (const Ov13Reg &r : kOv13Common) if (write16(b, 0x36, r.reg, r.val)) ++wrOk;
            for (const Ov13Reg &r : kOv13Mode2104) if (write16(b, 0x36, r.reg, r.val)) ++wrOk;
        } else {
            wrOk += applyRegs(b, s.slave, kOv13bInit, sizeof(kOv13bInit)/sizeof(CamReg16));
            if (modeId == 1) wrOk += applyRegs(b, s.slave, kOv13bMode2, sizeof(kOv13bMode2)/sizeof(CamReg16));
            else wrOk += applyRegs(b, s.slave, kOv13bMode1, sizeof(kOv13bMode1)/sizeof(CamReg16));
        }
        // OmniVision OV13B10 indoor exposure (~25ms) + 4x analog gain
        (void)write16(b, 0x36, 0x3500, 0x00); (void)write16(b, 0x36, 0x3501, 0x06); (void)write16(b, 0x36, 0x3502, 0x00);
        (void)write16(b, 0x36, 0x3508, 0x04); (void)write16(b, 0x36, 0x3509, 0x00);
        (void)write16(b, 0x36, 0x0100, 0x01);
    } else if (sensorId == 3) {
        wrOk += applyRegs(b, s.slave, kS5k3k1Init, sizeof(kS5k3k1Init)/sizeof(CamReg16));
        if (modeId == 1) wrOk += applyRegs(b, s.slave, kS5k3k1Mode2, sizeof(kS5k3k1Mode2)/sizeof(CamReg16));
        else wrOk += applyRegs(b, s.slave, kS5k3k1Mode1, sizeof(kS5k3k1Mode1)/sizeof(CamReg16));
        // Samsung S5K3K1 indoor exposure (~25ms) + 4x analog gain
        (void)write16_2(b, s.slave, 0x0202, 0x0600);
        (void)write16_2(b, s.slave, 0x0204, 0x0080);
        (void)write16_2(b, s.slave, 0x0100, 0x0100);
    }
    uint8_t *dmaVa = static_cast<uint8_t *>(gCamDmaBuf->getBytesNoCopy());
    if (dmaVa) memset(dmaVa, 0x5A, 4096);
    gActiveSensor = sensorId;
    gActiveMode = modeId;
    gActiveW = w;
    gActiveH = h;
    gActiveStride = stride;
    // Stock AK7314 readCodeSettings: 8-bit register 0x84, two bytes.
    if ((sensorId == 0 || sensorId == 3) && idle(b)) {
        start(b);
        bool addr = writeByte(b, 0x18) == 1;
        bool ok = addr && writeByte(b, 0x84) == 1;
        if (ok) { start(b); ok = writeByte(b, 0x19) == 1; }
        int hi = ok ? readByte(b, true) : -1;
        int lo = hi >= 0 ? readByte(b, false) : -1;
        stop(b);
        IOLog("[fuxi-cam] AF511 s=%u ack=%u read=%u raw=%x\n",
              (unsigned)sensorId, (unsigned)addr, (unsigned)(lo >= 0),
              lo >= 0 ? (unsigned)((hi << 8) | lo) : 0u);
    }
    gAecExp = sensorId == 1 ? 0x0520u : 0x0600u;
    gAecGain = sensorId == 1 ? 0x0100u : 0x0400u;
    __atomic_store_n(&gStreamActive, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&gWorkerRunning, 1, __ATOMIC_RELEASE);
    thread_t th = nullptr;
    if (kernel_thread_start(liveStreamLoop, nullptr, &th) != KERN_SUCCESS) {
        __atomic_store_n(&gWorkerRunning, 0, __ATOMIC_RELEASE);
        stopStreamLocked();
        return -3;
    }
    thread_deallocate(th);
    IOSleep(120);
    uint32_t dmaChg = 0, w0 = 0;
    if (dmaVa) {
        for (uint32_t i = 0; i < 4096; ++i) if (dmaVa[i] != 0x5A) ++dmaChg;
        w0 = *reinterpret_cast<uint32_t *>(dmaVa);
    }
    IOLog("[fuxi-cam] live %s started (id=%u mode=%u %ux%u stride=%u wr=%u physt=0x%x rx=0x%x rdi0=0x%x dma=%u/4096 w0=0x%x pa=0x%llx)\n",
          s.name, sensorId, modeId, w, h, stride, wrOk,
          rd32(gLivePhy.va, 0x10b0u), rd32(gLiveCsid.va, 0x9cu), rd32(gLiveCsid.va, 0xecu), dmaChg, w0, gCamDmaPa);
    return 0;
}
