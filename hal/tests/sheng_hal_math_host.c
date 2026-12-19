/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Host ASan/UBSan tests for hal/ShengAudioHalMath.h.
 * Build & run:
 *   cc -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined hal/tests/sheng_hal_math_host.c -lm -o /tmp/sheng_hal_test && /tmp/sheng_hal_test */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../ShengAudioHalMath.h"

static int gChecks = 0;
#define CHECK(cond) do { \
    ++gChecks; \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

static void test_timeline_19_2mhz(void) {
    /* 19.2 MHz timer -> 400.0 ticks/frame @ 48 kHz -> q32 = 400 << 32. */
    const uint64_t q32 = (uint64_t)((((__uint128_t)1000000000ULL * 12ULL) << 32) / (48000ULL * 625ULL));
    CHECK(q32 == (400ULL << 32));

    const uint64_t anchor = 1000000000ULL;
    CHECK(sheng_hal_frames_now(anchor, anchor, q32) == 0);
    CHECK(sheng_hal_frames_now(anchor, anchor - 10, q32) == 0);
    CHECK(sheng_hal_frames_now(anchor, anchor + 400ULL * 48000ULL, q32) == 48000ULL);
    CHECK(sheng_hal_host_for_frame(anchor, 48000ULL, q32) == anchor + 19200000ULL);

    /* Multi-day uptime (7 days = ~29 billion frames) must never overflow 128-bit math. */
    const uint64_t seven_days_frames = 7ULL * 86400ULL * 48000ULL;
    const uint64_t seven_days_host = sheng_hal_host_for_frame(anchor, seven_days_frames, q32);
    CHECK(sheng_hal_frames_now(anchor, seven_days_host, q32) == seven_days_frames);

    /* Zero timestamp steps cleanly every 65536 frames on the shared timeline from io_start_frame. */
    double st = -1.0;
    uint64_t ht = 0;
    const uint64_t start_f = 123456ULL;
    sheng_hal_zero_timestamp(anchor, q32, start_f, 65536u,
                             sheng_hal_host_for_frame(anchor, start_f + 10000ULL, q32), &st, &ht);
    CHECK(st == (double)start_f);
    CHECK(ht == sheng_hal_host_for_frame(anchor, start_f, q32));

    sheng_hal_zero_timestamp(anchor, q32, start_f, 65536u,
                             sheng_hal_host_for_frame(anchor, start_f + 65536ULL * 3ULL + 42ULL, q32), &st, &ht);
    CHECK(st == (double)(start_f + 196608ULL));
    CHECK(ht == sheng_hal_host_for_frame(anchor, start_f + 196608ULL, q32));
}

static void test_volume_and_mix(void) {
    CHECK(sheng_hal_scalar_to_db(0.0f) == SHENG_HAL_MIN_DB);
    CHECK(sheng_hal_scalar_to_db(1.0f) == 0.0f);
    CHECK(sheng_hal_db_to_scalar(SHENG_HAL_MIN_DB) == 0.0f);
    CHECK(fabsf(sheng_hal_db_to_scalar(0.0f) - 1.0f) < 1e-5f);
    const float s = 0.75f;
    CHECK(fabsf(sheng_hal_db_to_scalar(sheng_hal_scalar_to_db(s)) - s) < 1e-5f);
    /* UniXNU-sheng curve check: scalar 1/3 -> -16 dB (loud mid-range, fine low end). */
    CHECK(fabsf(sheng_hal_scalar_to_db(1.0f / 3.0f) - (-16.0f)) < 1e-4f);
    CHECK(sheng_hal_gain_from_scalar(0.75f, true) == 0.0f);
    CHECK(sheng_hal_gain_from_scalar(0.0f, false) == 0.0f);
    CHECK(fabsf(sheng_hal_gain_from_scalar(1.0f, false) - 1.0f) < 1e-5f);

    /* Additive mix with wrap-around and saturation clamping. */
    int16_t ring[8 * 2];
    memset(ring, 0, sizeof(ring));
    const float src1[4 * 2] = { 0.5f, -0.5f, 0.75f, -0.75f, 1.0f, -1.0f, 0.25f, 0.25f };
    uint32_t peak1 = sheng_hal_mix_write_stereo(ring, 8u, 6u, src1, 4u, 1.0f);
    CHECK(peak1 == 32767u);
    CHECK(ring[6 * 2] == 16384 && ring[6 * 2 + 1] == -16384);
    CHECK(ring[7 * 2] == 24575 && ring[7 * 2 + 1] == -24575);
    CHECK(ring[0 * 2] == 32767 && ring[0 * 2 + 1] == -32767);
    CHECK(ring[1 * 2] == 8192 && ring[1 * 2 + 1] == 8192);

    /* Second overlapping context adds & saturates cleanly without overflow. */
    const float src2[2 * 2] = { 0.75f, -0.75f, 0.5f, -0.5f };
    (void)sheng_hal_mix_write_stereo(ring, 8u, 7u, src2, 2u, 1.0f);
    CHECK(ring[7 * 2] == 32767 && ring[7 * 2 + 1] == -32768);
    CHECK(ring[0 * 2] == 32767 && ring[0 * 2 + 1] == -32768);

    /* Capture mono read + wrap. */
    int16_t cap[4] = { 0, 16384, -16384, -32768 };
    float dst[4] = {};
    sheng_hal_read_capture_mono(cap, 4u, 2u, dst, 4u);
    CHECK(fabsf(dst[0] - (-0.5f)) < 1e-5f);
    CHECK(fabsf(dst[1] - (-1.0f)) < 1e-5f);
    CHECK(fabsf(dst[2] - 0.0f) < 1e-5f);
    CHECK(fabsf(dst[3] - 0.5f) < 1e-5f);

    /* Interval buckets. */
    CHECK(sheng_hal_interval_bucket(10u) == 0u);
    CHECK(sheng_hal_interval_bucket(21u) == 1u);
    CHECK(sheng_hal_interval_bucket(30u) == 2u);
    CHECK(sheng_hal_interval_bucket(70u) == 3u);
    CHECK(sheng_hal_interval_bucket(120u) == 4u);
    CHECK(sheng_hal_interval_bucket(200u) == 5u);
}

static void test_arm64_host_clock_decoder(void) {
    /* Pattern 1: BTI c + ADRP x8, +0x1000 + LDR d0, [x8, #0x40] + RET */
    const uint64_t pc = 0x1a0001234ULL;
    const uint32_t adrp_x8_plus1 = 0xb0000008u; /* immlo=1, immhi=0 -> imm21=+1 -> +0x1000 */
    const uint32_t ldr_d0_x8_0x40 = 0xfd402100u; /* uimm12 = 8 (*8 = 0x40), rn = 8, rt = 0 */
    const uint32_t seq1[4] = { 0xd503245fu, adrp_x8_plus1, ldr_d0_x8_0x40, 0xd65f03c0u };
    CHECK(sheng_hal_decode_arm64_f64_load(seq1, pc, 4u) == ((pc & ~0xfffULL) + 0x1000ULL + 0x40ULL));

    /* Pattern 2: ADRP x9, +0 + ADD x9, x9, #0x120 + LDR d0, [x9] + RET */
    const uint32_t adrp_x9_0 = 0x90000009u;
    const uint32_t add_x9_0x120 = 0x91048129u; /* imm12 = 0x120, rn = 9, rd = 9 */
    const uint32_t ldr_d0_x9_0 = 0xfd400120u;
    const uint32_t seq2[4] = { adrp_x9_0, add_x9_0x120, ldr_d0_x9_0, 0xd65f03c0u };
    CHECK(sheng_hal_decode_arm64_f64_load(seq2, pc, 4u) == ((pc & ~0xfffULL) + 0x120ULL));

    /* Pattern 3: LDR d0, #simm19 (+0x20 -> simm19 = +8) */
    const uint32_t ldr_d0_lit = 0x5c000100u; /* (8 << 5) = 0x100 */
    const uint32_t seq3[2] = { ldr_d0_lit, 0xd65f03c0u };
    CHECK(sheng_hal_decode_arm64_f64_load(seq3, pc, 2u) == (pc + 0x20ULL));

    /* Branch thunk: B +0x10 (simm26 = +4) */
    CHECK(sheng_hal_decode_arm64_branch(0x14000004u, pc) == (pc + 0x10ULL));
    /* Negative branch: B -0x10 (simm26 = -4 = 0x03fffffc) */
    CHECK(sheng_hal_decode_arm64_branch(0x17fffffcu, pc) == (pc - 0x10ULL));
    CHECK(sheng_hal_decode_arm64_branch(0xd503201fu, pc) == 0ULL);
}

static void test_timeline_24mhz(void) {
    /* Active 24 MHz virtual timebase -> 500.0 ticks/frame @ 48 kHz -> q32 = 500 << 32. */
    const uint64_t q32 = (uint64_t)((((__uint128_t)1000000000ULL * 3ULL) << 32) / (48000ULL * 125ULL));
    CHECK(q32 == (500ULL << 32));

    const uint64_t anchor = 2400000000ULL;
    CHECK(sheng_hal_frames_now(anchor, anchor + 500ULL * 48000ULL, q32) == 48000ULL);
    CHECK(sheng_hal_host_for_frame(anchor, 48000ULL, q32) == anchor + 24000000ULL);

    const uint64_t seven_days_frames = 7ULL * 86400ULL * 48000ULL;
    const uint64_t seven_days_host = sheng_hal_host_for_frame(anchor, seven_days_frames, q32);
    CHECK(sheng_hal_frames_now(anchor, seven_days_host, q32) == seven_days_frames);

    /* Exact IEEE-754 clock constant bit patterns. */
    union { double d; uint64_t u; } v;
    v.d = 24000000.0;       CHECK(v.u == SHENG_HAL_APPLE_CLOCK_BITS);
    v.d = 19200000.0;       CHECK(v.u == SHENG_HAL_FUXI_CLOCK_BITS);
    v.d = 1.0 / 24000000.0; CHECK(v.u == SHENG_HAL_APPLE_INV_CLOCK_BITS);
    v.d = 1.0 / 19200000.0; CHECK(v.u == SHENG_HAL_FUXI_INV_CLOCK_BITS);
}

int main(void) {
    test_timeline_19_2mhz();
    test_timeline_24mhz();
    test_volume_and_mix();
    test_arm64_host_clock_decoder();
    printf("sheng_hal_math_host: PASS (%d checks)\n", gChecks);
    return 0;
}
