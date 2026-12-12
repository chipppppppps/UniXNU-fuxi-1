/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Freestanding pure-C11/C++17 Qualcomm PM8550B High-Voltage Haptics (HAP525_HV) register core for Xiaomi 13 (fuxi).
 * Register map verified verbatim against Qualcomm SM8550 (kalama) qcom-hv-haptics.c and Xiaomi 13 abl-fdt qcom,hv-haptics@f000:
 *   SID 7, PPID 0x7f0 = HAPTICS_CFG (0xf000), PPID 0x7f1 = HAPTICS_PATTERN (0xf100), PPID 0x7f2 = HAPTICS_HBOOST (0xf200).
 *   Factory LRA: qcom,lra-period-us = 5882 (0x16fa, ~170.0 Hz), qcom,vmax-mv = 1200 (0x4b0), qcom,brake-mode = 1 (CL_BRAKE),
 *   qcom,brake-pattern = [0xff, 0x3f, 0x1f], qcom,drv-sig-shape = 1 (WF_SINE), qcom,brake-sig-shape = 1 (WF_SINE),
 *   factory effect_0 PATTERN1 period = 6667 us (0x1a0b), 8-sample symmetric ramp [0x1f,0x3f,0x5f,0x7f,0x17f,0x15f,0x13f,0x11f].
 * Pure bus-callback design so Linux host ASan+UBSan unit tests drive the exact same code against a PM8550B model. */
#ifndef FUXI_HAPTICS_CORE_H
#define FUXI_HAPTICS_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    /* SPMI PPIDs on SM8550 PM8550B (SID 7). */
    FUXI_HAP_PPID_CFG = 0x7f0u,
    FUXI_HAP_PPID_PTN = 0x7f1u,
    FUXI_HAP_PPID_HBST = 0x7f2u,

    /* HAPTICS_CFG (0xf000) registers. */
    FUXI_HAP_CFG_REV1 = 0x00u,
    FUXI_HAP_CFG_REV2 = 0x01u,
    FUXI_HAP_CFG_TYPE = 0x04u,
    FUXI_HAP_CFG_SUBTYPE = 0x05u,
    FUXI_HAP_CFG_STATUS_DATA_MSB = 0x09u,
    FUXI_HAP_CFG_STATUS_DATA_LSB = 0x0Au,
    FUXI_HAP_CFG_HPWR_INTF = 0x0Bu,
    FUXI_HAP_CFG_FAULT_STATUS = 0x0Cu,
    FUXI_HAP_CFG_HW_CONFIG = 0x0Du,
    FUXI_HAP_CFG_LRA_IMPEDANCE = 0x0Eu,
    FUXI_HAP_CFG_EN_CTL = 0x46u,
    FUXI_HAP_CFG_VMAX = 0x48u,
    FUXI_HAP_CFG_DRV_WF_SEL = 0x49u,
    FUXI_HAP_CFG_TRIG_PRIORITY = 0x4Bu,
    FUXI_HAP_CFG_SPMI_PLAY = 0x4Cu,
    FUXI_HAP_CFG_SWR_ACCESS = 0x4Eu,
    FUXI_HAP_CFG_BRAKE_MODE_CFG = 0x50u,
    FUXI_HAP_CFG_TLRA_OL_HIGH = 0x5Cu,
    FUXI_HAP_CFG_TLRA_OL_LOW = 0x5Du,
    FUXI_HAP_CFG_DRV_DUTY_CFG = 0x60u,
    FUXI_HAP_CFG_AUTORES_CFG = 0x63u,
    FUXI_HAP_CFG_FAULT_CLR = 0x66u,
    FUXI_HAP_CFG_VMAX_HDRM = 0x67u,
    FUXI_HAP_CFG_VSET_CFG = 0x68u,
    FUXI_HAP_CFG_MOD_STATUS_SEL = 0x70u,
    FUXI_HAP_CFG_MOD_STATUS_XT = 0x71u,
    FUXI_HAP_CFG_CAL_EN = 0x72u,
    FUXI_HAP_CFG_HPWR_INTF_CTL = 0x80u,

    /* HAPTICS_PATTERN (0xf100) registers. */
    FUXI_HAP_PTN_REV2 = 0x01u,
    FUXI_HAP_PTN_DIRECT_PLAY = 0x26u,
    FUXI_HAP_PTN_PTRN1_TLRA_MSB = 0x30u,
    FUXI_HAP_PTN_PTRN1_TLRA_LSB = 0x31u,
    FUXI_HAP_PTN_PTRN1_CFG = 0x34u, /* 8 samples x 3 bytes = 24 bytes (0x34..0x4B) */
    FUXI_HAP_PTN_BRAKE_AMP = 0x70u, /* 8 bytes (0x70..0x77) */

    /* HAPTICS_HBOOST (0xf200) registers (read-only audit). */
    FUXI_HAP_HBST_REV1 = 0x00u,
    FUXI_HAP_HBST_REV2 = 0x01u,
    FUXI_HAP_HBST_STATUS4 = 0x0Bu,
    FUXI_HAP_HBST_HW_CTRL_FOLLOW = 0x41u,
    FUXI_HAP_HBST_VREG_EN = 0x46u,
    FUXI_HAP_HBST_CLAMP = 0x70u,

    /* Hardware revisions (HAP525_HV = PM8550B). */
    FUXI_HAP_CFG_V4 = 0x04u,
    FUXI_HAP_PTN_V4 = 0x04u,

    /* Bitfields. */
    FUXI_HAP_HPWR_STATUS_MASK = 0x03u,
    FUXI_HAP_HPWR_DISABLED = 0x00u,
    FUXI_HAP_HPWR_READY = 0x03u,
    FUXI_HAP_HV_DRIVER_BIT = 1u << 1,
    FUXI_HAP_SWR_IGNORE_BIT = 1u << 4,
    FUXI_HAP_EN_BIT = 1u << 7,
    FUXI_HAP_PLAY_EN_BIT = 1u << 7,
    FUXI_HAP_BRAKE_EN_BIT = 1u << 3,
    FUXI_HAP_PAT_SRC_DIRECT = 1u,
    FUXI_HAP_PAT_SRC_PATTERN1 = 2u,
    FUXI_HAP_WF_SINE = 1u,
    FUXI_HAP_DRV_WF_MASK = 0x13u, /* DRV_WF_FMT_BIT (bit 4) | DRV_WF_SEL_MASK (bits 1:0) */
    FUXI_HAP_BRAKE_CL = 1u << 6,  /* CL_BRAKE = 1 << 6, sine_gain = 0 << 2, WF_SINE = 1 */
    FUXI_HAP_BRAKE_CFG_MASK = 0xCFu,
    FUXI_HAP_AUTORES_EN_BIT = 1u << 7,
    FUXI_HAP_FAULT_CLR_ALL = 0x07u, /* SC | AUTO_RES | HPWR_RDY */
    FUXI_HAP_CAL_RC_CLK_MASK = 0x0Cu,
    FUXI_HAP_CAL_RC_CLK_AUTO = 0x04u,
    FUXI_HAP_CLAMP_5V_BIT = 1u << 0,

    /* Scaling & Xiaomi 13 factory calibration constants. */
    FUXI_HAP_VMAX_HV_STEP_MV = 50u,
    FUXI_HAP_VMAX_MV_STEP_MV = 32u,
    FUXI_HAP_TLRA_STEP_US = 5u,
    FUXI_HAP_TLRA_MAX_US = 20475u,
    FUXI_HAP_LRA_PERIOD_US = 5882u,    /* 0x16fa (~170.0 Hz) */
    FUXI_HAP_TAP_PERIOD_US = 6667u,    /* 0x1a0b (effect_0) */
    FUXI_HAP_MAX_DIRECT_VMAX_MV = 2400u, /* continuous direct-play cap (well below 5 V clamp) */
    FUXI_HAP_MAX_STREAM_VMAX_MV = 2400u, /* real-time CoreHaptics/Actuator stream cap (clean non-buzzing HV level) */
    FUXI_HAP_MAX_TAP_VMAX_MV = 3600u,    /* Xiaomi 13 factory effect_0 qcom,wf-vmax-mv = 0xe10 */
    FUXI_HAP_MAX_SINE_AMP = 0x7Fu,       /* 2's complement signed 8-bit positive max for WF_SINE */
    FUXI_HAP_MIN_DURATION_MS = 10u,
    FUXI_HAP_MAX_DURATION_MS = 2000u,
    FUXI_HAP_HPWR_SETTLE_POLLS = 10u,
    FUXI_HAP_BRAKE_WAIT_POLLS = 12u,
};

typedef enum {
    FUXI_HAP_BLK_CFG = 0,
    FUXI_HAP_BLK_PTN = 1,
    FUXI_HAP_BLK_HBST = 2,
} fuxi_hap_block_t;

typedef struct {
    int (*read8)(void *ctx, fuxi_hap_block_t blk, uint8_t reg, uint8_t *val);
    int (*write8)(void *ctx, fuxi_hap_block_t blk, uint8_t reg, uint8_t val);
    void (*sleep_us)(void *ctx, uint32_t us);
    void *ctx;
} fuxi_hap_bus_t;

typedef struct {
    fuxi_hap_bus_t bus;
    uint8_t cfg_rev1;
    uint8_t cfg_rev2;
    uint8_t cfg_type;
    uint8_t cfg_subtype;
    uint8_t ptn_rev2;
    uint16_t hbst_rev;
    uint8_t is_hv;
    uint8_t clamp_5v;
    uint8_t has_hbst;
    uint8_t initialized;
    uint8_t last_fault;
    uint8_t streaming;
    uint8_t cur_amp;
    uint32_t pulses_ok;
    uint32_t taps_ok;
    uint32_t errors;
} fuxi_hap_dev_t;

static inline uint16_t fuxi_hap_encode_tlra(uint32_t period_us) {
    if (period_us < FUXI_HAP_TLRA_STEP_US) period_us = FUXI_HAP_TLRA_STEP_US;
    if (period_us > FUXI_HAP_TLRA_MAX_US) period_us = FUXI_HAP_TLRA_MAX_US;
    return (uint16_t)((period_us / FUXI_HAP_TLRA_STEP_US) & 0x0FFFu);
}

static inline uint8_t fuxi_hap_encode_vmax(uint32_t vmax_mv, uint32_t cap_mv, uint8_t is_hv, uint8_t clamp_5v) {
    const uint32_t step = is_hv ? FUXI_HAP_VMAX_HV_STEP_MV : FUXI_HAP_VMAX_MV_STEP_MV;
    if (vmax_mv > cap_mv) vmax_mv = cap_mv;
    if (clamp_5v && vmax_mv > 5000u) vmax_mv = 5000u;
    uint32_t code = vmax_mv / step;
    if (code > 0xFFu) code = 0xFFu;
    return (uint8_t)code;
}

static inline uint32_t fuxi_hap_clamp_duration_ms(uint32_t duration_ms) {
    if (duration_ms < FUXI_HAP_MIN_DURATION_MS) return FUXI_HAP_MIN_DURATION_MS;
    if (duration_ms > FUXI_HAP_MAX_DURATION_MS) return FUXI_HAP_MAX_DURATION_MS;
    return duration_ms;
}

static inline uint8_t fuxi_hap_strength_to_amp(uint32_t strength_milli) {
    if (strength_milli == 0u) return 0u;
    if (strength_milli > 1000u) strength_milli = 1000u;
    /* WF_SINE uses 8-bit 2's complement amplitude (0x01..0x7F = positive full scale). */
    uint32_t amp = (strength_milli * FUXI_HAP_MAX_SINE_AMP + 500u) / 1000u;
    if (amp == 0u) amp = 1u;
    if (amp > FUXI_HAP_MAX_SINE_AMP) amp = FUXI_HAP_MAX_SINE_AMP;
    return (uint8_t)amp;
}

static inline int fuxi_hap_masked_write(fuxi_hap_dev_t *d, fuxi_hap_block_t blk, uint8_t reg, uint8_t mask, uint8_t val) {
    uint8_t cur = 0;
    int rc = d->bus.read8(d->bus.ctx, blk, reg, &cur);
    if (rc) return rc;
    uint8_t next = (uint8_t)((cur & (uint8_t)~mask) | (val & mask));
    return d->bus.write8(d->bus.ctx, blk, reg, next);
}

static inline int fuxi_hap_module_enable(fuxi_hap_dev_t *d, uint8_t en) {
    return d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_EN_CTL, en ? (uint8_t)FUXI_HAP_EN_BIT : (uint8_t)0u);
}

static inline int fuxi_hap_toggle_enable(fuxi_hap_dev_t *d) {
    d->bus.sleep_us(d->bus.ctx, 100u);
    int rc = fuxi_hap_module_enable(d, 0u);
    if (rc) return rc;
    d->bus.sleep_us(d->bus.ctx, 100u);
    return fuxi_hap_module_enable(d, 1u);
}

static inline int fuxi_hap_check_hpwr(fuxi_hap_dev_t *d) {
    for (unsigned i = 0; i < FUXI_HAP_HPWR_SETTLE_POLLS; ++i) {
        uint8_t val = 0;
        int rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_HPWR_INTF, &val);
        if (rc) return rc;
        val &= FUXI_HAP_HPWR_STATUS_MASK;
        if (val == FUXI_HAP_HPWR_DISABLED || val == FUXI_HAP_HPWR_READY) return 0;
        d->bus.sleep_us(d->bus.ctx, 1000u);
    }
    (void)fuxi_hap_toggle_enable(d);
    return -16; /* EBUSY */
}

static inline int fuxi_hap_set_vmax(fuxi_hap_dev_t *d, uint32_t vmax_mv, uint32_t cap_mv) {
    const uint8_t code = fuxi_hap_encode_vmax(vmax_mv, cap_mv, d->is_hv, d->clamp_5v);
    int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_VMAX, code);
    if (rc) return rc;
    return fuxi_hap_check_hpwr(d);
}

static inline int fuxi_hap_wait_brake_done(fuxi_hap_dev_t *d) {
    for (unsigned i = 0; i < FUXI_HAP_BRAKE_WAIT_POLLS; ++i) {
        d->bus.sleep_us(d->bus.ctx, FUXI_HAP_LRA_PERIOD_US / 2u);
        uint8_t val = 0;
        int rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_HPWR_INTF, &val);
        if (rc) return rc;
        if ((val & FUXI_HAP_HPWR_STATUS_MASK) == FUXI_HAP_HPWR_DISABLED) return 0;
    }
    return fuxi_hap_toggle_enable(d);
}

/* Probe revisions, verify HAP525_HV (PM8550B), and apply Xiaomi 13 factory LRA + brake + effect_0 PATTERN1 configuration.
 * Leaves module disabled (HAPTICS_EN = 0) on return so standby current is zero. Returns 0 on success, negative error code on failure. */
static inline int fuxi_hap_probe_and_init(fuxi_hap_dev_t *d) {
    if (!d || !d->bus.read8 || !d->bus.write8 || !d->bus.sleep_us) return -22;
    d->initialized = 0;

    int rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_REV1, &d->cfg_rev1);
    if (rc) return -101;
    rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_REV2, &d->cfg_rev2);
    if (rc) return -102;
    rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_TYPE, &d->cfg_type);
    if (rc) return -103;
    rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SUBTYPE, &d->cfg_subtype);
    if (rc) return -104;
    rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_REV2, &d->ptn_rev2);
    if (rc) return -105;

    if (d->cfg_rev2 != FUXI_HAP_CFG_V4 || d->ptn_rev2 != FUXI_HAP_PTN_V4) return -106;

    if (d->has_hbst) {
        uint8_t r1 = 0, r2 = 0, clamp = 0;
        if (d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_REV1, &r1) == 0 &&
            d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_REV2, &r2) == 0) {
            d->hbst_rev = (uint16_t)(((uint16_t)r2 << 8) | r1);
        }
        if (d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_CLAMP, &clamp) == 0) {
            d->clamp_5v = (clamp & FUXI_HAP_CLAMP_5V_BIT) ? 1u : 0u;
        }
    }

    uint8_t hw_cfg = 0;
    rc = d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_HW_CONFIG, &hw_cfg);
    if (rc) return -107;
    d->is_hv = (hw_cfg & FUXI_HAP_HV_DRIVER_BIT) ? 1u : 0u;

    /* Ensure stopped before modifying configuration, and prevent SoundWire slave from masking SPMI play. */
    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY, 0u);
    if (rc) return -108;
    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SWR_ACCESS, 0u);
    if (rc) return -108;
    rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_TRIG_PRIORITY,
                               FUXI_HAP_SWR_IGNORE_BIT, FUXI_HAP_SWR_IGNORE_BIT);
    if (rc) return -108;
    rc = fuxi_hap_module_enable(d, 0u);
    if (rc) return -109;

    /* Clear any boot-time faults and record status. */
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_STATUS, &d->last_fault);
    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_CLR, FUXI_HAP_FAULT_CLR_ALL);
    if (rc) return -110;

    /* Nominal VMAX = 1200 mV (Xiaomi 13 qcom,vmax-mv = 0x4b0). */
    rc = fuxi_hap_set_vmax(d, FUXI_HAP_MAX_DIRECT_VMAX_MV, FUXI_HAP_MAX_DIRECT_VMAX_MV);
    if (rc) return -111;

    /* Sine drive waveform in 2's complement format (qcom,drv-sig-shape = 1). */
    rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_DRV_WF_SEL, FUXI_HAP_DRV_WF_MASK, FUXI_HAP_WF_SINE);
    if (rc) return -112;

    /* Closed-loop sine braking (qcom,brake-mode = 1, qcom,brake-sig-shape = 1) + factory brake samples [ff 3f 1f]. */
    rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_BRAKE_MODE_CFG,
                               FUXI_HAP_BRAKE_CFG_MASK, FUXI_HAP_BRAKE_CL | FUXI_HAP_WF_SINE);
    if (rc) return -113;
    static const uint8_t kBrake[8] = {0xFFu, 0x3Fu, 0x1Fu, 0u, 0u, 0u, 0u, 0u};
    for (uint8_t i = 0; i < 8u; ++i) {
        rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, (uint8_t)(FUXI_HAP_PTN_BRAKE_AMP + i), kBrake[i]);
        if (rc) return -114;
    }

    /* Auto RC clock calibration + Xiaomi 13 open-loop LRA period (5882 us -> 0x0498). */
    rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_CAL_EN,
                               FUXI_HAP_CAL_RC_CLK_MASK, FUXI_HAP_CAL_RC_CLK_AUTO);
    if (rc) return -115;
    const uint16_t tlra = fuxi_hap_encode_tlra(FUXI_HAP_LRA_PERIOD_US);
    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_TLRA_OL_HIGH, (uint8_t)((tlra >> 8) & 0x0Fu));
    if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_TLRA_OL_LOW, (uint8_t)(tlra & 0xFFu));
    if (rc) return -116;

    /* Preload Xiaomi 13 factory effect_0 into PATTERN1 (period = 6667 us, 8 symmetric 1-T_LRA ramp samples). */
    const uint16_t tap_tlra = fuxi_hap_encode_tlra(FUXI_HAP_TAP_PERIOD_US);
    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_PTRN1_TLRA_MSB, (uint8_t)((tap_tlra >> 8) & 0x0Fu));
    if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_PTRN1_TLRA_LSB, (uint8_t)(tap_tlra & 0xFFu));
    if (rc) return -117;

    static const uint16_t kTapAmp[8] = {0x01Fu, 0x03Fu, 0x05Fu, 0x07Fu, 0x17Fu, 0x15Fu, 0x13Fu, 0x11Fu};
    for (uint8_t i = 0; i < 8u; ++i) {
        const uint8_t base = (uint8_t)(FUXI_HAP_PTN_PTRN1_CFG + i * 3u);
        rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, base, 0u); /* f_lra_x2=0, period=T_LRA(0) */
        if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, (uint8_t)(base + 1u), (uint8_t)((kTapAmp[i] >> 8) & 0x01u));
        if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, (uint8_t)(base + 2u), (uint8_t)(kTapAmp[i] & 0xFFu));
        if (rc) return -118;
    }

    d->initialized = 1u;
    return 0;
}

static inline int fuxi_hap_stop(fuxi_hap_dev_t *d) {
    if (!d || !d->bus.write8) return -22;
    int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY, 0u);
    if (!rc) rc = fuxi_hap_wait_brake_done(d);
    int rc2 = fuxi_hap_module_enable(d, 0u);
    return rc ? rc : rc2;
}

/* Crisp ~53 ms tactile tap using Xiaomi 13's factory effect_0 PATTERN1 waveform (strength_milli: 1..1000). */
static inline int fuxi_hap_play_tap(fuxi_hap_dev_t *d, uint32_t strength_milli) {
    if (!d || !d->initialized) return -19;
    if (strength_milli == 0u) return 0;
    if (strength_milli > 1000u) strength_milli = 1000u;

    uint32_t vmax_mv = (strength_milli * FUXI_HAP_MAX_TAP_VMAX_MV) / 1000u;
    if (vmax_mv < 600u) vmax_mv = 600u;

    int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_CLR, FUXI_HAP_FAULT_CLR_ALL);
    if (!rc) rc = fuxi_hap_set_vmax(d, vmax_mv, FUXI_HAP_MAX_TAP_VMAX_MV);
    /* Factory effect_0 sets qcom,wf-auto-res-disable and zero brake pattern (self-braking symmetric ramp). */
    if (!rc) rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_AUTORES_CFG, FUXI_HAP_AUTORES_EN_BIT, 0u);
    if (!rc) rc = fuxi_hap_module_enable(d, 1u);
    if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY,
                                (uint8_t)(FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_PAT_SRC_PATTERN1));
    if (rc) {
        d->errors += 1u;
        (void)fuxi_hap_stop(d);
        return rc;
    }

    /* 8 samples x 6667 us = 53.3 ms + 5 ms margin. */
    d->bus.sleep_us(d->bus.ctx, 58000u);

    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY, FUXI_HAP_PAT_SRC_PATTERN1);
    if (!rc) rc = fuxi_hap_wait_brake_done(d);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_STATUS, &d->last_fault);
    int rc2 = fuxi_hap_module_enable(d, 0u);
    if (rc || rc2) {
        d->errors += 1u;
        return rc ? rc : rc2;
    }
    d->taps_ok += 1u;
    return 0;
}

typedef struct {
    uint8_t hpwr_intf;
    uint8_t fault_status;
    uint8_t en_ctl;
    uint8_t vmax;
    uint8_t spmi_play;
    uint8_t drv_duty;
    uint8_t vmax_hdrm;
    uint8_t vset_cfg;
    uint8_t hbst_status4;
    uint8_t hbst_follow;
    uint8_t hbst_vreg_en;
    uint8_t lra_imp;
    uint8_t mod_src;
    uint8_t trig_prio;
    uint8_t swr_acc;
    uint8_t drv_wf;
    uint8_t ptn_direct;
    uint8_t hpwr_ctl;
} fuxi_hap_diag_t;

static inline void fuxi_hap_read_diag(fuxi_hap_dev_t *d, fuxi_hap_diag_t *out) {
    if (!d || !out || !d->bus.read8) return;
    out->hpwr_intf = 0u; out->fault_status = 0u; out->en_ctl = 0u; out->vmax = 0u;
    out->spmi_play = 0u; out->drv_duty = 0u; out->vmax_hdrm = 0u; out->vset_cfg = 0u;
    out->hbst_status4 = 0u; out->hbst_follow = 0u; out->hbst_vreg_en = 0u;
    out->lra_imp = 0u; out->mod_src = 0u; out->trig_prio = 0u; out->swr_acc = 0u;
    out->drv_wf = 0u; out->ptn_direct = 0u; out->hpwr_ctl = 0u;
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_HPWR_INTF, &out->hpwr_intf);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_STATUS, &out->fault_status);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_EN_CTL, &out->en_ctl);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_VMAX, &out->vmax);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY, &out->spmi_play);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_DRV_DUTY_CFG, &out->drv_duty);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_VMAX_HDRM, &out->vmax_hdrm);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_VSET_CFG, &out->vset_cfg);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_LRA_IMPEDANCE, &out->lra_imp);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_TRIG_PRIORITY, &out->trig_prio);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SWR_ACCESS, &out->swr_acc);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_DRV_WF_SEL, &out->drv_wf);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_HPWR_INTF_CTL, &out->hpwr_ctl);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_DIRECT_PLAY, &out->ptn_direct);
    if (d->bus.write8) {
        (void)d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_MOD_STATUS_XT, 0u);
        (void)d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_MOD_STATUS_SEL, 5u);
        (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_STATUS_DATA_LSB, &out->mod_src);
    }
    if (d->has_hbst) {
        (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_STATUS4, &out->hbst_status4);
        (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_HW_CTRL_FOLLOW, &out->hbst_follow);
        (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_HBST, FUXI_HAP_HBST_VREG_EN, &out->hbst_vreg_en);
    }
}

/* Arbitrary duration DIRECT_PLAY buzz (strength_milli: 1..1000, duration_ms clamped to 10..2000 ms, hard VMAX <= 1200 mV). */
static inline int fuxi_hap_play_direct_diag(fuxi_hap_dev_t *d, uint32_t strength_milli, uint32_t duration_ms, fuxi_hap_diag_t *mid_diag) {
    if (!d || !d->initialized) return -19;
    if (strength_milli == 0u) return 0;

    const uint8_t amp = fuxi_hap_strength_to_amp(strength_milli);
    const uint32_t ms = fuxi_hap_clamp_duration_ms(duration_ms);

    int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_CLR, FUXI_HAP_FAULT_CLR_ALL);
    if (!rc) rc = fuxi_hap_set_vmax(d, FUXI_HAP_MAX_DIRECT_VMAX_MV, FUXI_HAP_MAX_DIRECT_VMAX_MV);
    if (!rc) rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_AUTORES_CFG,
                                        FUXI_HAP_AUTORES_EN_BIT, FUXI_HAP_AUTORES_EN_BIT);
    if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_DIRECT_PLAY, amp);
    if (!rc) rc = fuxi_hap_module_enable(d, 1u);
    if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY,
                                (uint8_t)(FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT));
    if (rc) {
        d->errors += 1u;
        (void)fuxi_hap_stop(d);
        return rc;
    }

    if (mid_diag && ms >= 20u) {
        d->bus.sleep_us(d->bus.ctx, 20000u);
        fuxi_hap_read_diag(d, mid_diag);
        if (ms > 20u) d->bus.sleep_us(d->bus.ctx, (ms - 20u) * 1000u);
    } else {
        d->bus.sleep_us(d->bus.ctx, ms * 1000u);
        if (mid_diag) fuxi_hap_read_diag(d, mid_diag);
    }

    rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY,
                       (uint8_t)(FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT));
    if (!rc) rc = fuxi_hap_wait_brake_done(d);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_STATUS, &d->last_fault);
    int rc2 = fuxi_hap_module_enable(d, 0u);
    if (rc || rc2) {
        d->errors += 1u;
        return rc ? rc : rc2;
    }
    d->pulses_ok += 1u;
    return 0;
}

static inline int fuxi_hap_play_direct(fuxi_hap_dev_t *d, uint32_t strength_milli, uint32_t duration_ms) {
    return fuxi_hap_play_direct_diag(d, strength_milli, duration_ms, NULL);
}

/* Non-blocking real-time DIRECT_PLAY stream start or live amplitude update (amp: 1..0x7F, 2400 mV HV-LRA).
 * Leaves the LRA running without sleeping or braking between consecutive CoreAudio Actuator IO cycles. */
static inline int fuxi_hap_stream_start_or_update(fuxi_hap_dev_t *d, uint8_t amp) {
    if (!d || !d->initialized) return -19;
    if (amp == 0u) return 0;
    if (amp > FUXI_HAP_MAX_SINE_AMP) amp = FUXI_HAP_MAX_SINE_AMP;

    if (!d->streaming) {
        int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_CLR, FUXI_HAP_FAULT_CLR_ALL);
        if (!rc) rc = fuxi_hap_set_vmax(d, FUXI_HAP_MAX_STREAM_VMAX_MV, FUXI_HAP_MAX_STREAM_VMAX_MV);
        if (!rc) rc = fuxi_hap_masked_write(d, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_AUTORES_CFG,
                                            FUXI_HAP_AUTORES_EN_BIT, FUXI_HAP_AUTORES_EN_BIT);
        if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_DIRECT_PLAY, amp);
        if (!rc) rc = fuxi_hap_module_enable(d, 1u);
        if (!rc) rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY,
                                    (uint8_t)(FUXI_HAP_PLAY_EN_BIT | FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT));
        if (rc) {
            d->errors += 1u;
            (void)fuxi_hap_stop(d);
            d->streaming = 0u;
            d->cur_amp = 0u;
            return rc;
        }
        d->streaming = 1u;
        d->cur_amp = amp;
        d->pulses_ok += 1u;
        return 0;
    }

    if (amp != d->cur_amp) {
        int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_PTN, FUXI_HAP_PTN_DIRECT_PLAY, amp);
        if (rc) {
            d->errors += 1u;
            return rc;
        }
        d->cur_amp = amp;
    }
    return 0;
}

/* Crisp closed-loop brake shutdown when the Actuator stream goes silent past its hold deadline. */
static inline int fuxi_hap_stream_stop(fuxi_hap_dev_t *d) {
    if (!d || !d->initialized) return -19;
    if (!d->streaming) return 0;

    int rc = d->bus.write8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_SPMI_PLAY,
                           (uint8_t)(FUXI_HAP_BRAKE_EN_BIT | FUXI_HAP_PAT_SRC_DIRECT));
    if (!rc) rc = fuxi_hap_wait_brake_done(d);
    (void)d->bus.read8(d->bus.ctx, FUXI_HAP_BLK_CFG, FUXI_HAP_CFG_FAULT_STATUS, &d->last_fault);
    int rc2 = fuxi_hap_module_enable(d, 0u);
    d->streaming = 0u;
    d->cur_amp = 0u;
    if (rc || rc2) {
        d->errors += 1u;
        return rc ? rc : rc2;
    }
    return 0;
}

#ifdef __cplusplus
}
#endif

#endif /* FUXI_HAPTICS_CORE_H */
