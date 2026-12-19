/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* fuxi r352: SensorsCompass.c (22 KiB of code) does not fit below the kernel collection's data; the compass service is off
 * (fuxisensors bit 6 clear), so its entry points do nothing: biases are never applied, no report is ever built. */
#include "SensorsCompass.h"
/* r404: the fusion runs in user space (fuxi-sensord.m, the same SensorsCompass.c). The calls that would feed it are recorded here in
 * order and read through FuxiSpuClient selector 7. One writer (the sensors thread). */
extern uint64_t mach_absolute_time(void);
struct fuxi_compass_sample {uint64_t ts; int32_t v[4]; int32_t acc; uint32_t type;};   /* type: 1 accel 2 gyro 3 mag 4 mag_cal 5 rotv */
enum {kRing = 128};
struct fuxi_compass_sample *fuxi_compass_ring;   /* kRing samples, allocated by fuxi_sensors.c (the kernel data segment is full) */
static volatile uint32_t gHead;
static void record(uint32_t type, const int32_t *v, unsigned n, int32_t acc, uint64_t ts)
{
    const uint32_t h = gHead;
    if (!fuxi_compass_ring) return;
    struct fuxi_compass_sample *s = &fuxi_compass_ring[h % kRing];
    for (unsigned i = 0; i < 4; ++i) s->v[i] = i < n ? v[i] : 0;
    s->ts = ts ? ts : mach_absolute_time();
    s->acc = acc;
    s->type = type;
    __atomic_store_n(&gHead, h + 1, __ATOMIC_RELEASE);
}
/* Copies the samples after *cursor, oldest first; a reader that fell behind (or starts) skips ahead. */
uint32_t fuxi_compass_ring_read(uint32_t *cursor, struct fuxi_compass_sample *out, uint32_t max)
{
    const uint32_t h = __atomic_load_n(&gHead, __ATOMIC_ACQUIRE);
    uint32_t c = *cursor, n = 0;
    if (h - c > kRing - 16) c = h > kRing - 16 ? h - (kRing - 16) : 0;
    for (; c != h && n < max; ++c, ++n) out[n] = fuxi_compass_ring[c % kRing];
    *cursor = c;
    return n;
}

void sns_compass_init(SnsCompass *s) {(void)s;}
void sns_compass_set_mode(SnsCompass *s, uint32_t m) {(void)s; (void)m;}
void sns_compass_set_default_mag_bias(SnsCompass *s, const int32_t b[3]) {(void)s; (void)b;}
int sns_compass_apply_mag_bias(const SnsCompass *s, const int32_t raw[3], int32_t out[3]) {(void)s; if (out != raw) for (int i = 0; i < 3; ++i) out[i] = raw[i]; return 0;}
int sns_compass_apply_gyro_bias(const SnsCompass *s, const int32_t raw[3], int32_t out[3]) {(void)s; if (out != raw) for (int i = 0; i < 3; ++i) out[i] = raw[i]; return 0;}
void sns_compass_reset_session(SnsCompass *s) {(void)s;}
int sns_compass_parse_mag_bias(const char *spec, int32_t out[3]) {(void)spec; out[0] = out[1] = out[2] = 0; return -1;}
int sns_compass_encode_persisted_bias(const int32_t b[3], uint8_t out[SNS_COMPASS_PERSIST_BYTES]) {(void)b; (void)out; return -1;}
int sns_compass_decode_persisted_bias(const uint8_t in[SNS_COMPASS_PERSIST_BYTES], int32_t b[3]) {(void)in; (void)b; return -1;}
int sns_compass_load_persisted_mag_bias(SnsCompass *s, const int32_t b[3]) {(void)s; (void)b; return -1;}
int sns_compass_get_persistable_bias(const SnsCompass *s, int32_t b[3]) {(void)s; (void)b; return -1;}
uint32_t sns_compass_bias_drift_mut(const int32_t l[3], const int32_t r[3]) {(void)l; (void)r; return 0;}
void sns_compass_set_accel(SnsCompass *s, const int32_t a[3]) {(void)s; record(1, a, 3, 0, 0);}
void sns_compass_set_gyro(SnsCompass *s, const int32_t g[3]) {(void)s; (void)g;}
void sns_compass_set_gyro_ts(SnsCompass *s, const int32_t g[3], uint64_t t) {(void)s; record(2, g, 3, 0, t);}
void sns_compass_set_mag(SnsCompass *s, const int32_t m[3], int32_t a) {(void)s; record(3, m, 3, a, 0);}
void sns_compass_set_mag_cal(SnsCompass *s, const int32_t b[3], int32_t a) {(void)s; record(4, b, 3, a, 0);}
int sns_compass_set_rotv(SnsCompass *s, const uint32_t q[4], int32_t a) {(void)s; record(5, (const int32_t *)q, 4, a, 0); return 0;}
void sns_compass_rotv_bounced(SnsCompass *s) {(void)s;}
int sns_compass_build_report(SnsCompass *s, uint8_t out[SNS_COMPASS_REPORT_BYTES], int32_t *h) {(void)s; (void)out; (void)h; return -1;}
