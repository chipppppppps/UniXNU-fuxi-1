/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Host ASan+UBSan unit test suite for package/FuxiHapticsCore.h (PM8550B HAP525_HV register model). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "FuxiHapticsCore.h"

static unsigned g_checks = 0;
static unsigned g_fails = 0;

#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { \
        fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg)); \
        g_fails++; \
    } \
} while (0)

typedef struct {
    uint8_t regs[3][256];
    uint32_t write_count;
    uint32_t total_sleep_us;
    uint32_t busy_hpwr_reads;
    uint8_t play_seen_en;
    uint8_t play_last_on;
    uint8_t fault_clr_seen;
} MockPm8550b;

static int mock_read8(void *ctx, fuxi_hap_block_t blk, uint8_t reg, uint8_t *val) {
    MockPm8550b *m = (MockPm8550b *)ctx;
    if (blk == FUXI_HAP_BLK_CFG && reg == FUXI_HAP_CFG_HPWR_INTF && m->busy_hpwr_reads > 0) {
        m->busy_hpwr_reads--;
        *val = 1u; /* transitioning */
        return 0;
    }
    *val = m->regs[blk][reg];
    return 0;
}

static int mock_write8(void *ctx, fuxi_hap_block_t blk, uint8_t reg, uint8_t val) {
    MockPm8550b *m = (MockPm8550b *)ctx;
    m->regs[blk][reg] = val;
    m->write_count++;
    if (blk == FUXI_HAP_BLK_CFG && reg == FUXI_HAP_CFG_SPMI_PLAY && (val & FUXI_HAP_PLAY_EN_BIT)) {
        m->play_seen_en = 1u;
        m->play_last_on = val;
    }
    if (blk == FUXI_HAP_BLK_CFG && reg == FUXI_HAP_CFG_FAULT_CLR && val == FUXI_HAP_FAULT_CLR_ALL) {
        m->fault_clr_seen = 1u;
        m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_FAULT_STATUS] = 0u;
    }
    return 0;
}

static void mock_sleep_us(void *ctx, uint32_t us) {
    MockPm8550b *m = (MockPm8550b *)ctx;
    m->total_sleep_us += us;
}

static void init_mock(MockPm8550b *m, fuxi_hap_dev_t *d) {
    memset(m, 0, sizeof *m);
    memset(d, 0, sizeof *d);
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_REV1] = 0x01u;
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_REV2] = FUXI_HAP_CFG_V4;
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_TYPE] = 0x1Bu;
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_SUBTYPE] = 0x01u;
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_HW_CONFIG] = FUXI_HAP_HV_DRIVER_BIT;
    m->regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_HPWR_INTF] = FUXI_HAP_HPWR_DISABLED;
    m->regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_REV2] = FUXI_HAP_PTN_V4;
    m->regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_REV1] = 0x02u;
    m->regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_REV2] = 0x00u;
    m->regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_CLAMP] = FUXI_HAP_CLAMP_5V_BIT;

    d->bus.read8 = mock_read8;
    d->bus.write8 = mock_write8;
    d->bus.sleep_us = mock_sleep_us;
    d->bus.ctx = m;
    d->has_hbst = 1u;
}

int main(void) {
    /* 1. Encoding helpers & safety clamps. */
    CHECK(fuxi_hap_encode_tlra(5882u) == 0x0498u, "5882 us -> 1176 (0x0498)");
    CHECK(fuxi_hap_encode_tlra(6667u) == 0x0535u, "6667 us -> 1333 (0x0535)");
    CHECK(fuxi_hap_encode_tlra(0u) == 1u, "min TLRA clamp");
    CHECK(fuxi_hap_encode_tlra(99999u) == 0x0FFFu, "max TLRA clamp");

    CHECK(fuxi_hap_encode_vmax(1200u, 1200u, 1u, 1u) == 24u, "1200 mV HV = 24 * 50 mV");
    CHECK(fuxi_hap_encode_vmax(9000u, 1200u, 1u, 1u) == 24u, "continuous VMAX hard-capped at 1200 mV");
    CHECK(fuxi_hap_encode_vmax(3600u, 2400u, 1u, 1u) == 48u, "tap VMAX hard-capped at 2400 mV");
    CHECK(fuxi_hap_encode_vmax(1200u, 1200u, 0u, 0u) == 37u, "1200 mV MV = 37 * 32 mV");

    CHECK(fuxi_hap_clamp_duration_ms(0u) == 10u, "duration min 10 ms");
    CHECK(fuxi_hap_clamp_duration_ms(50u) == 50u, "duration passthrough");
    CHECK(fuxi_hap_clamp_duration_ms(99999u) == 2000u, "duration max 2000 ms");

    CHECK(fuxi_hap_strength_to_amp(0u) == 0u, "strength 0 -> 0");
    CHECK(fuxi_hap_strength_to_amp(1u) == 1u, "strength 1 -> >=1");
    CHECK(fuxi_hap_strength_to_amp(500u) == 64u, "strength 500 -> 64 (2's complement WF_SINE)");
    CHECK(fuxi_hap_strength_to_amp(1000u) == 0x7Fu, "strength 1000 -> 0x7F positive max");
    CHECK(fuxi_hap_strength_to_amp(5000u) == 0x7Fu, "strength >1000 clamped to 0x7F");

    /* 2. Reject wrong hardware revision with zero register writes. */
    MockPm8550b m;
    fuxi_hap_dev_t d;
    init_mock(&m, &d);
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_REV2] = 0x02u;
    CHECK(fuxi_hap_probe_and_init(&d) == -106, "reject non-HAP525_HV revision");
    CHECK(m.write_count == 0u, "zero writes on wrong hardware revision");
    CHECK(d.initialized == 0u, "not marked initialized");
    CHECK(fuxi_hap_play_tap(&d, 800u) == -19, "refuse tap when uninitialized");
    CHECK(fuxi_hap_play_direct(&d, 800u, 50u) == -19, "refuse direct play when uninitialized");

    /* 3. Full Xiaomi 13 HAP525_HV init verification. */
    init_mock(&m, &d);
    CHECK(fuxi_hap_probe_and_init(&d) == 0, "HAP525_HV probe & init succeeds");
    CHECK(d.initialized == 1u && d.is_hv == 1u && d.clamp_5v == 1u, "flags parsed");
    CHECK(d.hbst_rev == 0x0002u, "hBoost revision parsed");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_EN_CTL] == 0u, "idle HAPTICS_EN == 0 after init");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_SWR_ACCESS] == 0u, "SWR_ACCESS cleared on init");
    CHECK((m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_TRIG_PRIORITY] & FUXI_HAP_SWR_IGNORE_BIT) != 0u, "SWR_IGNORE enabled on init");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VMAX] == 48u, "init VMAX == 2400 mV");
    CHECK((m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_DRV_WF_SEL] & FUXI_HAP_DRV_WF_MASK) == FUXI_HAP_WF_SINE, "WF_SINE");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_BRAKE_MODE_CFG] == (FUXI_HAP_BRAKE_CL | FUXI_HAP_WF_SINE), "CL_BRAKE + SINE");
    CHECK(m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_BRAKE_AMP] == 0xFFu &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_BRAKE_AMP + 1] == 0x3Fu &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_BRAKE_AMP + 2] == 0x1Fu &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_BRAKE_AMP + 3] == 0u, "factory brake pattern loaded");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_TLRA_OL_HIGH] == 0x04u &&
          m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_TLRA_OL_LOW] == 0x98u, "LRA 5882 us programmed");
    CHECK(m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_PTRN1_TLRA_MSB] == 0x05u &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_PTRN1_TLRA_LSB] == 0x35u, "PATTERN1 6667 us programmed");
    CHECK(m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_PTRN1_CFG + 4 * 3 + 1] == 0x01u &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_PTRN1_CFG + 4 * 3 + 2] == 0x7Fu, "effect_0 negative peak sample 0x17f");

    /* 4. Crisp PATTERN1 tap playback + clean shutdown. */
    m.play_seen_en = 0; m.fault_clr_seen = 0; m.total_sleep_us = 0;
    CHECK(fuxi_hap_play_tap(&d, 750u) == 0, "PATTERN1 tap succeeds");
    CHECK(m.fault_clr_seen == 1u, "faults cleared before tap");
    CHECK(m.play_seen_en == 1u && m.play_last_on == (FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_PAT_SRC_PATTERN1), "SPMI_PLAY PATTERN1 triggered");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VMAX] == 54u, "750/1000 * 3600 = 2700 mV -> 54 * 50 mV");
    CHECK((m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_AUTORES_CFG] & FUXI_HAP_AUTORES_EN_BIT) == 0u, "autores disabled for effect_0");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_SPMI_PLAY] == FUXI_HAP_PAT_SRC_PATTERN1, "PLAY_EN cleared after tap");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_EN_CTL] == 0u, "HAPTICS_EN == 0 after tap");
    CHECK(d.taps_ok == 1u && d.errors == 0u, "tap counter incremented");

    /* 5. DIRECT_PLAY playback + duration clamp + active braking + clean shutdown. */
    m.play_seen_en = 0; m.total_sleep_us = 0;
    CHECK(fuxi_hap_play_direct(&d, 800u, 5000u) == 0, "DIRECT_PLAY succeeds with clamped duration");
    CHECK(m.play_seen_en == 1u && m.play_last_on == (FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT),
          "SPMI_PLAY DIRECT_PLAY + BRAKE triggered");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VMAX] == 48u, "DIRECT_PLAY VMAX <= 2400 mV");
    CHECK(m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_DIRECT_PLAY] == 102u, "800/1000 -> amp 102 (0x66)");
    CHECK((m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_AUTORES_CFG] & FUXI_HAP_AUTORES_EN_BIT) != 0u, "autores enabled for DIRECT_PLAY");
    CHECK(m.total_sleep_us >= 2000000u && m.total_sleep_us < 2050000u, "duration clamped to 2000 ms + brake poll");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_EN_CTL] == 0u, "HAPTICS_EN == 0 after DIRECT_PLAY");
    CHECK(d.pulses_ok == 1u && d.errors == 0u, "pulse counter incremented");

    /* 6. HPWR settle busy timeout triggers recovery toggle and safe error return. */
    m.busy_hpwr_reads = 20u;
    CHECK(fuxi_hap_play_tap(&d, 500u) == -16, "HPWR busy timeout returns EBUSY");
    CHECK(d.errors == 1u, "error counter incremented");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_EN_CTL] == 0u, "safe EN=0 after error recovery");

    /* 7. Mid-pulse diagnostic snapshot captures live HPWR/HBOOST/CFG registers. */
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_HPWR_INTF] = FUXI_HAP_HPWR_READY;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_DRV_DUTY_CFG] = 0x10u;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VMAX_HDRM] = 0x14u;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VSET_CFG] = 0x01u;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_LRA_IMPEDANCE] = 0x24u;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_STATUS_DATA_LSB] = 0x01u;
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_HPWR_INTF_CTL] = 0x00u;
    m.regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_HW_CTRL_FOLLOW] = 0xE0u;
    m.regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_VREG_EN] = 0x80u;
    m.regs[FUXI_HAP_BLK_HBST][FUXI_HAP_HBST_STATUS4] = 0x01u;
    fuxi_hap_diag_t diag = {};
    CHECK(fuxi_hap_play_direct_diag(&d, 1000u, 300u, &diag) == 0, "DIRECT_PLAY with mid-pulse diag succeeds");
    CHECK(diag.hpwr_intf == FUXI_HAP_HPWR_READY && diag.en_ctl == FUXI_HAP_EN_BIT, "mid-pulse HPWR ready and EN=1");
    CHECK(diag.spmi_play == (FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT), "mid-pulse SPMI_PLAY active");
    CHECK(diag.hbst_follow == 0xE0u && diag.hbst_vreg_en == 0x80u && diag.hbst_status4 == 0x01u, "mid-pulse HBOOST snapshot");
    CHECK(diag.drv_duty == 0x10u && diag.vmax_hdrm == 0x14u && diag.vset_cfg == 0x01u, "mid-pulse CFG snapshot");
    CHECK(diag.lra_imp == 0x24u && diag.mod_src == 0x01u && diag.ptn_direct == 0x7Fu, "mid-pulse coil impedance, mod_src, and direct amplitude");

    /* 8. Zero-strength no-op. */
    CHECK(fuxi_hap_play_tap(&d, 0u) == 0 && fuxi_hap_play_direct(&d, 0u, 100u) == 0, "strength 0 is no-op");

    /* 9. Real-time non-blocking DIRECT_PLAY streaming (2400 mV, live amp update, closed-loop brake stop). */
    m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_HPWR_INTF] = FUXI_HAP_HPWR_DISABLED;
    m.play_seen_en = 0; m.total_sleep_us = 0;
    const uint32_t pulses_before = d.pulses_ok;
    CHECK(fuxi_hap_stream_start_or_update(&d, 0x55u) == 0, "stream start succeeds");
    CHECK(d.streaming == 1u && d.cur_amp == 0x55u && d.pulses_ok == pulses_before + 1u, "stream state active");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_VMAX] == 48u, "stream VMAX == 2400 mV (48 * 50 mV)");
    CHECK(m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_DIRECT_PLAY] == 0x55u, "stream initial amp written");
    CHECK(m.total_sleep_us == 0u, "stream start does not sleep/block");
    const uint32_t writes_after_start = m.write_count;
    CHECK(fuxi_hap_stream_start_or_update(&d, 0x55u) == 0 && m.write_count == writes_after_start, "redundant amp update skipped");
    CHECK(fuxi_hap_stream_start_or_update(&d, 0xFFu) == 0 && d.cur_amp == 0x7Fu &&
          m.regs[FUXI_HAP_BLK_PTN][FUXI_HAP_PTN_DIRECT_PLAY] == 0x7Fu && m.write_count == writes_after_start + 1u,
          "live update clamps to 0x7F in 1 register write");
    CHECK(fuxi_hap_stream_stop(&d) == 0 && d.streaming == 0u && d.cur_amp == 0u, "stream stop succeeds");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_SPMI_PLAY] == (FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT),
          "stream stop leaves BRAKE_EN set while clearing PLAY_EN");
    CHECK(m.regs[FUXI_HAP_BLK_CFG][FUXI_HAP_CFG_EN_CTL] == 0u, "stream stop disables module");

    if (g_fails) {
        fprintf(stderr, "fuxi_haptics_host: %u/%u FAILED\n", g_fails, g_checks);
        return 1;
    }
    printf("fuxi_haptics_host: PASS (%u checks)\n", g_checks);
    return 0;
}
