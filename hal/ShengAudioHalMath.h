/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Pure, freestanding C11/C++17 math & decoding helpers for hal/ShengAudioPlugIn.c.
 * Host-tested under ASan/UBSan by hal/tests/sheng_hal_math_host.c. */
#ifndef SHENG_AUDIO_HAL_MATH_H
#define SHENG_AUDIO_HAL_MATH_H

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#ifndef __cplusplus
#include <stdbool.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define SHENG_HAL_APPLE_CLOCK_BITS      0x4176e36000000000ULL /* 24000000.0 */
#define SHENG_HAL_FUXI_CLOCK_BITS       0x41724f8000000000ULL /* 19200000.0 */
#define SHENG_HAL_APPLE_INV_CLOCK_BITS  0x3e665e9f80f29212ULL /* 1.0 / 24000000.0 */
#define SHENG_HAL_FUXI_INV_CLOCK_BITS   0x3e6bf647612f3696ULL /* 1.0 / 19200000.0 */
#define SHENG_HAL_MIN_DB                (-36.0f)
#define SHENG_HAL_MAX_DB                0.0f

/* Convert host timestamp to timeline frame count using 128-bit fixed-point arithmetic. */
static inline uint64_t sheng_hal_frames_now(uint64_t anchor_host, uint64_t now_host, uint64_t ticks_per_frame_q32) {
    if (!ticks_per_frame_q32 || now_host <= anchor_host) return 0u;
    return (uint64_t)((((__uint128_t)(now_host - anchor_host)) << 32) / ticks_per_frame_q32);
}

/* Convert timeline frame count back to host timestamp using 128-bit fixed-point arithmetic. */
static inline uint64_t sheng_hal_host_for_frame(uint64_t anchor_host, uint64_t frame, uint64_t ticks_per_frame_q32) {
    return anchor_host + (uint64_t)((((__uint128_t)frame) * ticks_per_frame_q32) >> 32);
}

/* Compute CoreAudio GetZeroTimeStamp values anchored at io_start_frame on the shared timeline,
 * stepped every ring_frames (matching UniXNU-sheng: sample time is on the shared timeline so
 * DoIOOperation writes directly at mOutputTime.mSampleTime). */
static inline void sheng_hal_zero_timestamp(uint64_t anchor_host, uint64_t ticks_per_frame_q32,
                                            uint64_t io_start_frame, uint32_t ring_frames,
                                            uint64_t now_host, double *out_sample_time,
                                            uint64_t *out_host_time) {
    const uint64_t now_frame = sheng_hal_frames_now(anchor_host, now_host, ticks_per_frame_q32);
    const uint64_t elapsed = now_frame >= io_start_frame ? (now_frame - io_start_frame) : 0u;
    const uint64_t period = ring_frames ? (uint64_t)ring_frames : 65536u;
    const uint64_t zts_frame = io_start_frame + (elapsed / period) * period;
    if (out_sample_time) *out_sample_time = (double)zts_frame;
    if (out_host_time) *out_host_time = sheng_hal_host_for_frame(anchor_host, zts_frame, ticks_per_frame_q32);
}

/* Standard CoreAudio scalar [0..1] <-> dB [-36..0] mapping matching UniXNU-sheng:
 * squared taper over (1 - scalar) so 1/3 slider is -16 dB (loud in the middle, fine near bottom). */
static inline float sheng_hal_clamp_f(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float sheng_hal_scalar_to_db(float scalar) {
    const float r = 1.0f - sheng_hal_clamp_f(scalar, 0.0f, 1.0f);
    return SHENG_HAL_MIN_DB * r * r;
}

static inline float sheng_hal_db_to_scalar(float db) {
    if (db <= SHENG_HAL_MIN_DB) return 0.0f;
    if (db >= SHENG_HAL_MAX_DB) return 1.0f;
    return 1.0f - sqrtf(sheng_hal_clamp_f(db / SHENG_HAL_MIN_DB, 0.0f, 1.0f));
}

static inline float sheng_hal_gain_from_scalar(float scalar, bool muted) {
    if (muted || scalar <= 0.0f) return 0.0f;
    return powf(10.0f, sheng_hal_scalar_to_db(scalar) * 0.05f);
}

/* Saturating additive mix of interleaved stereo float32 samples into 16-bit signed playback ring.
 * AudioProbe clears every period right after submitting it to ADSP (and clears the ring on startOutput),
 * so adding supports both normal single-context output (0 + sample) and multi-context overlapping mixes.
 * Returns pre-volume peak scaled to [0..32767]. */
static inline uint32_t sheng_hal_mix_write_stereo(int16_t *ring, uint32_t ring_frames, uint64_t start_frame,
                                                  const float *src_interleaved, uint32_t frame_count, float gain) {
    if (!ring || !ring_frames || !src_interleaved || !frame_count) return 0u;
    float peak_f = 0.0f;
    const float scale = gain * 32767.0f;
    for (uint32_t i = 0; i < frame_count; ++i) {
        const float l = src_interleaved[2u * i];
        const float r = src_interleaved[2u * i + 1u];
        const float al = fabsf(l);
        const float ar = fabsf(r);
        if (al > peak_f) peak_f = al;
        if (ar > peak_f) peak_f = ar;

        const uint32_t pos = (uint32_t)((start_frame + i) % ring_frames) * 2u;
        const float sl = sheng_hal_clamp_f(l * scale, -32768.0f, 32767.0f);
        const float sr = sheng_hal_clamp_f(r * scale, -32768.0f, 32767.0f);
        int32_t nl = (int32_t)ring[pos] + (int32_t)lrintf(sl);
        int32_t nr = (int32_t)ring[pos + 1u] + (int32_t)lrintf(sr);
        if (nl > 32767) nl = 32767;
        else if (nl < -32768) nl = -32768;
        if (nr > 32767) nr = 32767;
        else if (nr < -32768) nr = -32768;
        ring[pos] = (int16_t)nl;
        ring[pos + 1u] = (int16_t)nr;
    }
    if (peak_f > 1.0f) peak_f = 1.0f;
    return (uint32_t)(peak_f * 32767.0f + 0.5f);
}

/* Read mono 16-bit capture ring into float32 buffer. */
static inline void sheng_hal_read_capture_mono(const int16_t *ring, uint32_t ring_frames, uint64_t start_frame,
                                               float *dst, uint32_t frame_count) {
    if (!dst || !frame_count) return;
    if (!ring || !ring_frames) {
        for (uint32_t i = 0; i < frame_count; ++i) dst[i] = 0.0f;
        return;
    }
    for (uint32_t i = 0; i < frame_count; ++i) {
        const uint32_t pos = (uint32_t)((start_frame + i) % ring_frames);
        dst[i] = (float)ring[pos] * (1.0f / 32768.0f);
    }
}

/* Bucket IO write-to-write interval (ms) into ShengAudioDiag::interval[6]: <15, <25, <40, <80, <160, >=160. */
static inline uint32_t sheng_hal_interval_bucket(uint64_t delta_ms) {
    if (delta_ms < 15u) return 0u;
    if (delta_ms < 25u) return 1u;
    if (delta_ms < 40u) return 2u;
    if (delta_ms < 80u) return 3u;
    if (delta_ms < 160u) return 4u;
    return 5u;
}

/* Decode the PC-relative address of a 64-bit FP constant loaded by an ARM64 function (such as
 * CoreAudio's AudioGetHostClockFrequency returning 24000000.0).
 * Supports:
 * - ADRP xN, #page + LDR d0, [xN, #uimm12*8]
 * - ADRP xN, #page + ADD xN, xN, #imm12 + LDR d0, [xN, #uimm12*8]
 * - LDR d0, #simm19 (literal load)
 * - Optional leading BTI/PACIBSP prologues or single-hop unconditional B thunk.
 * Returns 0 if no load address can be decoded within max_insns instructions. */
static inline uint64_t sheng_hal_decode_arm64_f64_load(const uint32_t *insns, uint64_t pc_base, size_t max_insns) {
    if (!insns || max_insns == 0u) return 0u;
    uint64_t reg_val[32];
    bool reg_valid[32];
    for (unsigned r = 0; r < 32u; ++r) {
        reg_val[r] = 0u;
        reg_valid[r] = false;
    }
    for (size_t i = 0; i < max_insns; ++i) {
        const uint32_t w = insns[i];
        const uint64_t pc = pc_base + (uint64_t)i * 4u;
        /* RET */
        if (w == 0xd65f03c0u || w == 0xd65f0fffu || w == 0xd65f0bffu) break;
        /* LDR Dt, #simm19 (64-bit SIMD&FP literal: opc=01, V=1 -> 0x5c000000) */
        if ((w & 0xff000000u) == 0x5c000000u) {
            int64_t simm19 = (int64_t)((w >> 5) & 0x7ffffu);
            if (simm19 & (1LL << 18)) simm19 -= (1LL << 19);
            return pc + (((uint64_t)simm19) << 2);
        }
        /* ADRP Xd, #imm21 */
        if ((w & 0x9f000000u) == 0x90000000u) {
            const uint32_t rd = w & 31u;
            int64_t imm21 = (int64_t)(((w >> 5) & 0x7ffffu) << 2 | ((w >> 29) & 3u));
            if (imm21 & (1LL << 20)) imm21 -= (1LL << 21);
            reg_val[rd] = (pc & ~0xfffULL) + (((uint64_t)imm21) << 12);
            reg_valid[rd] = true;
            continue;
        }
        /* ADR Xd, #imm21 */
        if ((w & 0x9f000000u) == 0x10000000u) {
            const uint32_t rd = w & 31u;
            int64_t imm21 = (int64_t)(((w >> 5) & 0x7ffffu) << 2 | ((w >> 29) & 3u));
            if (imm21 & (1LL << 20)) imm21 -= (1LL << 21);
            reg_val[rd] = pc + (uint64_t)imm21;
            reg_valid[rd] = true;
            continue;
        }
        /* ADD Xd, Xn, #imm12 (optionally shifted by 12) */
        if ((w & 0xff800000u) == 0x91000000u) {
            const uint32_t rd = w & 31u;
            const uint32_t rn = (w >> 5) & 31u;
            const uint32_t imm12 = (w >> 10) & 0xfffu;
            const uint32_t sh = (w >> 22) & 1u;
            if (reg_valid[rn]) {
                reg_val[rd] = reg_val[rn] + ((uint64_t)imm12 << (sh ? 12u : 0u));
                reg_valid[rd] = true;
            } else {
                reg_valid[rd] = false;
            }
            continue;
        }
        /* LDR Dt, [Xn, #uimm12*8] (64-bit FP unsigned offset load: 0xfd400000) */
        if ((w & 0xffc00000u) == 0xfd400000u) {
            const uint32_t rn = (w >> 5) & 31u;
            const uint32_t uimm = ((w >> 10) & 0xfffu) * 8u;
            if (reg_valid[rn]) return reg_val[rn] + (uint64_t)uimm;
        }
    }
    return 0u;
}

/* Follow a single unconditional ARM64 B #simm26 branch if present; returns target PC or 0. */
static inline uint64_t sheng_hal_decode_arm64_branch(uint32_t insn, uint64_t pc) {
    if ((insn & 0xfc000000u) != 0x14000000u) return 0u;
    int64_t simm26 = (int64_t)(insn & 0x03ffffffu);
    if (simm26 & (1LL << 25)) simm26 -= (1LL << 26);
    return pc + (((uint64_t)simm26) << 2);
}

#ifdef __cplusplus
}
#endif

#endif /* SHENG_AUDIO_HAL_MATH_H */
