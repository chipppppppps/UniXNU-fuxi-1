/* SPDX-License-Identifier: MIT
 * Xiaomi 13 (fuxi, SM8550) board glue for QcomXnuUsbDebug.
 *
 * Supplies the board-owned hooks referenced by QcomXnuUsbDebug.c without
 * introducing unresolved weak imports on arm64e PAC links:
 *   - qcom_reset_request(mode): verified SM8550 PSCI SYSTEM_RESET SMC conduit.
 *   - fuxi_audio_diag_run / fuxi_audio_diag_resources / fuxi_modem_diag_resources:
 *     refuse unimplemented audio/modem diagnostic ladder steps cleanly.
 */
#include <stdint.h>
#include <stddef.h>
#include "BootResetCore.h"

extern uintptr_t ml_io_map(uint64_t phys_addr, uint64_t size);

/* fuxi: USB gesture mailbox (TAP/SWP control verbs). The control worker fills args then bumps seq; the touch
 * driver (FuxiTouchProbe.cpp) polls seq and performs the gesture. args: x0 y0 x1 y1 (screen pixels) and ms. */
volatile uint32_t fuxi_usb_gesture_seq;
volatile int32_t fuxi_usb_gesture_args[5];

int qcom_reset_request(int mode);
int fuxi_audio_diag_run(unsigned int step);
unsigned int fuxi_audio_diag_resources(void);
unsigned int fuxi_modem_diag_resources(void);

int
qcom_reset_request(int mode)
{
    if (mode == 1) {
        /* fuxi (from yigezhong011-ops/ios-fuxi 2026-12-08): write the PMIC reboot-reason cell so the reset lands in
         * fastboot. ee must be 0 (qcom,ee = <0>); the SPMI write is retried, one dropped transaction must not cost the
         * host its fastboot. */
        struct br_arbiter a = {0};
        struct br_found f;
        a.ee = 0;
        a.core = (volatile uint32_t *)ml_io_map(0xc400000ULL, 0x3000ULL);
        a.cnfg = (volatile uint32_t *)ml_io_map(0xc42d000ULL, 0x4000ULL);
        if (a.core && a.cnfg && br_find(&a, &f) == 0 && f.owner == 0) {
            unsigned off = BR_OBS_APID_STRIDE * (unsigned)f.apid;
            uintptr_t obs_page = ml_io_map(0xc440000ULL + (off & ~4095u), 4096ULL);
            volatile uint32_t *chn = (volatile uint32_t *)ml_io_map(0xc500000ULL + BR_CHNL_APID_STRIDE * (unsigned)f.apid, 4096ULL);
            if (obs_page && chn) {
                uint8_t before = 0xff, after = 0xff;
                for (int tries = 0; tries < 3; ++tries)
                    if (br_set_bootloader((volatile uint32_t *)(obs_page + (off & 4095u)), chn, &a, 0, &before, &after) == 0) break;
            }
        }
    }
    __asm__ volatile(
        "msr daifset, #15\n"
        "movz w0, #9\n"
        "movk w0, #0x8400, lsl #16\n"
        "mov x1, xzr\n"
        "mov x2, xzr\n"
        "mov x3, xzr\n"
        "dsb sy\n"
        "smc #0\n"
        ::: "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
            "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15",
            "x16", "x17", "memory");
    for (;;) {
        __asm__ volatile("wfe" ::: "memory");
    }
}

int
fuxi_audio_diag_run(unsigned int step)
{
    (void)step;
    return -1; /* SXNU_DIAG_REFUSED */
}

unsigned int
fuxi_audio_diag_resources(void)
{
    return 0u;
}

__attribute__((weak)) unsigned int   /* fuxi r242: FuxiModemProbe.cpp has the real one */
fuxi_modem_diag_resources(void)
{
    return 0u;
}
