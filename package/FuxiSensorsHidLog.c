/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* fuxi r353: the sensors' HID side. The reference (FuxiSensorsHid.cpp) subclasses an in-kernel IOHIDEventService and builds
 * IOHIDEvents itself; this kernelcache is stripped, so the IOHIDEvent factories cannot be bound. Instead every sensor is a virtual
 * IOHIDDevice (NativeHidInput in sensor mode, built by build-fuxi-touch-hid-27.py) whose report descriptor IOHIDEventDriver parses:
 * the application collection carries Apple's usage (0xff00/3 accelerometer, 9 gyro, 0x0a magnetometer, 8 proximity) so clients find
 * the service as on a real iPhone, and the fields inside are HID Sensor-page axes (unit exponent -4) or the Consumer proximity
 * control, which IOHIDEventDriver turns into accelerometer/gyro/compass/proximity events. Ambient light has no IOHIDEventDriver
 * parser and is only logged for now. */
#include <stddef.h>
#include <stdint.h>
#include "fuxi_sensors_hid.h"

extern int printf(const char *, ...);
extern uint64_t mach_absolute_time(void);

typedef void (*fuxi_sensor_sink)(void *context, const uint8_t *report, uint32_t length);

/* Feature report 2: report interval and report latency (us); IOHIDEventDriver writes iOS's demand there (r394). */
#define INTERVAL \
    0x85, 0x02, 0x05, 0x20, 0x0a, 0x0e, 0x03, 0x0a, 0x1b, 0x03, 0x15, 0x00, 0x27, 0xff, 0xff, 0xff, 0x7f, 0x55, 0x00, 0x75, 0x20, \
    0x95, 0x02, 0xb1, 0x02
#define AXES(page_usage, x) \
    0x06, 0x00, 0xff, 0x09, page_usage, 0xa1, 0x01, INTERVAL, 0x85, 0x01, 0x05, 0x20, \
    0x0a, (x) & 0xff, (x) >> 8, 0x0a, ((x) + 1) & 0xff, ((x) + 1) >> 8, 0x0a, ((x) + 2) & 0xff, ((x) + 2) >> 8, \
    0x17, 0x00, 0x00, 0x00, 0x80, 0x27, 0xff, 0xff, 0xff, 0x7f, 0x55, 0x0c, 0x75, 0x20, 0x95, 0x03, 0x81, 0x02, 0xc0
static const uint8_t kAccel[] = {AXES(0x03, 0x0453)};
static const uint8_t kGyro[] = {AXES(0x09, 0x0457)};
static const uint8_t kMag[] = {AXES(0x0a, 0x0485)};
static const uint8_t kProx[] = {0x06, 0x00, 0xff, 0x09, 0x08, 0xa1, 0x01, 0x85, 0x01, 0x05, 0x0c, 0x0a, 0x09, 0x01,
                                0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, 0xc0};

/* Orientation: one bit per state on vendor usages 0xff0c/0x64..0x6a; IOHIDEventDriver turns a bit going 0 -> 1 into an orientation event. */
static const uint8_t kOrient[] = {0x05, 0x20, 0x09, 0x8a, 0xa1, 0x01, 0x85, 0x01, 0x06, 0x0c, 0xff, 0x19, 0x64, 0x29, 0x6a, 0x15, 0x00,
                                  0x25, 0x01, 0x75, 0x01, 0x95, 0x07, 0x81, 0x02, 0x75, 0x01, 0x95, 0x01, 0x81, 0x03,
                                  /* r396: vendor message 0xff15/2, the sample's 8-byte timestamp. IOHIDEventDriver attaches it to the event as a
                                   * child; CoreMotion reads 0 without it and drops every orientation as stale. */
                                  0x06, 0x00, 0xff, 0x09, 0x23, 0xa1, 0x00, 0x15, 0x00, 0x26, 0xff, 0x00, 0x06, 0x15, 0xff, 0x09, 0x02,
                                  0x95, 0x08, 0x75, 0x08, 0x81, 0x02, 0xc0, 0xc0};

/* The HID kinds that get a device (FUXI_SENSOR_*), and their descriptors. */
const uint8_t *fuxi_sensor_descriptor(int kind, size_t *length)
{
    const uint8_t *d = NULL;
    size_t n = 0;
    switch (kind) {
    case FUXI_SENSOR_ACCEL: d = kAccel; n = sizeof kAccel; break;
    case FUXI_SENSOR_GYRO: d = kGyro; n = sizeof kGyro; break;
    case FUXI_SENSOR_MAG: d = kMag; n = sizeof kMag; break;
    case FUXI_SENSOR_PROXIMITY: d = kProx; n = sizeof kProx; break;
    case FUXI_SENSOR_ORIENT: d = kOrient; n = sizeof kOrient; break;
    default: break;
    }
    if (length) *length = n;
    return d;
}

static fuxi_sensor_sink gSink[FUXI_SENSOR_HID_KINDS];
static void *gSinkContext[FUXI_SENSOR_HID_KINDS];
static int gOrient = -1, gOrientForced;
void fuxi_sensor_hid_set_sink(int kind, fuxi_sensor_sink sink, void *context)
{
    if (kind < 0 || kind >= FUXI_SENSOR_HID_KINDS) return;
    __atomic_store_n(&gSinkContext[kind], context, __ATOMIC_RELEASE);
    __atomic_store_n(&gSink[kind], sink, __ATOMIC_RELEASE);
    printf("[sensors] hid device for kind %d %s\n", kind, sink ? "up" : "down");
    if (sink && kind == FUXI_SENSOR_ORIENT) fuxi_sensors_hid_orientation_replay();
}

static fuxi_sensors_demand_fn gDemand;
static uint32_t gCount[FUXI_SENSOR_HID_KINDS], gDispatched, gUnbound;
static int32_t gLast[FUXI_SENSOR_HID_KINDS][3];
static uint64_t gNextSummary;
static const char *const kNames[FUXI_SENSOR_HID_KINDS] = {"accel", "gyro", "mag", "light", "prox", "pressure", "orient", "devmotion"};

int fuxi_sensors_hid_setup(fuxi_sensors_demand_fn demand)
{
    gDemand = demand;
    /* No client sets a detection mode on these devices: keep proximity and light streaming (motion: the forced rate, bit 5). */
    if (demand) {demand(FUXI_SENSOR_PROXIMITY, 1u); demand(FUXI_SENSOR_LIGHT, 1u);}
    return 0;
}
/* A feature report from IOHIDEventDriver (setReport, r394): report 2 of the motion sensors carries iOS's report interval. */
void fuxi_sensor_hid_feature(int kind, const uint8_t *r, uint32_t length)
{
    static unsigned logged;
    if (length >= 9 && r[0] == 2) {r++; length--;}
    if (kind < 0 || kind > FUXI_SENSOR_MAG || length < 4) return;
    const uint32_t us = (uint32_t)r[0] | (uint32_t)r[1] << 8 | (uint32_t)r[2] << 16 | (uint32_t)r[3] << 24;
    if (logged++ < 40) printf("[sensors] iOS asks %s every %u us\n", kNames[kind], us);
    if (gDemand) gDemand((unsigned)kind, us);
}
int fuxi_sensors_hid_publish(unsigned kind) {return kind < FUXI_SENSOR_HID_KINDS ? 0 : -1;}
int fuxi_sensors_hid_node(const char *name) {(void)name; return -1;}

static int32_t scaled(int32_t q16) {return (int32_t)(((int64_t)q16 * 10000) / 65536);}   /* Q16 -> units of 1e-4 */

void fuxi_sensors_hid_dispatch_sample(unsigned kind, uint64_t timestamp, int32_t v0, int32_t v1, int32_t v2)
{
    if (kind >= FUXI_SENSOR_HID_KINDS) return;
    gDispatched++;
    gLast[kind][0] = v0; gLast[kind][1] = v1; gLast[kind][2] = v2;
    if (!gCount[kind]++) printf("[sensors] first %s sample %d %d %d t=%llu\n", kNames[kind], v0, v1, v2, (unsigned long long)timestamp);
    fuxi_sensor_sink sink = __atomic_load_n(&gSink[kind], __ATOMIC_ACQUIRE);
    if (sink) {
        uint8_t r[13];
        uint32_t n;
        r[0] = 1;
        if (kind == FUXI_SENSOR_PROXIMITY) {
            r[1] = v0 ? 0xff : 0;
            n = 2;
        } else {
            const int32_t a[3] = {scaled(v0), scaled(v1), scaled(v2)};
            for (unsigned i = 0; i < 3; ++i)
                for (unsigned b = 0; b < 4; ++b) r[1 + 4 * i + b] = (uint8_t)((uint32_t)a[i] >> (8 * b));
            n = 13;
        }
        sink(__atomic_load_n(&gSinkContext[kind], __ATOMIC_ACQUIRE), r, n);
    } else {
        gUnbound++;
    }
    const uint64_t now = mach_absolute_time();
    if (now >= gNextSummary) {
        gNextSummary = now + 19200000ull * 30;   /* 19.2 MHz timebase: 30 s */
        printf("[sensors] samples accel %u (%d %d %d) gyro %u mag %u light %u (%d) prox %u (%d) unbound %u\n", gCount[0], gLast[0][0],
               gLast[0][1], gLast[0][2], gCount[1], gCount[2], gCount[3], gLast[3][0], gCount[4], gLast[4][0], gUnbound);
    }
}
static void orient_stamp(uint8_t out[8])
{
    const uint64_t us = mach_absolute_time() * 5 / 96;   /* 19.2 MHz timebase */
    for (unsigned b = 0; b < 8; ++b) out[b] = (uint8_t)(us >> (8 * b));
}
static void orient_send(fuxi_sensor_sink sink, uint8_t bits)
{
    uint8_t r[10] = {1, bits};
    orient_stamp(r + 2);
    sink(__atomic_load_n(&gSinkContext[FUXI_SENSOR_ORIENT], __ATOMIC_ACQUIRE), r, sizeof r);
}
static void orient_report(int state)
{
    fuxi_sensor_sink sink = __atomic_load_n(&gSink[FUXI_SENSOR_ORIENT], __ATOMIC_ACQUIRE);
    if (!sink || state < 0 || state > 6) return;
    orient_send(sink, (uint8_t)(1u << state));
}
void fuxi_sensors_hid_orientation(int state)
{
    static unsigned logged;
    if (gOrientForced) return;
    __atomic_store_n(&gOrient, state, __ATOMIC_RELEASE);
    if (logged++ < 40) printf("[sensors] orientation %d\n", state);
    orient_report(state);
}
/* r397: CoreMotion's "last orientation" reply: orientation, then the timestamp. */
int fuxi_sensors_hid_orientation_last(uint8_t reply[9])
{
    const int state = __atomic_load_n(&gOrient, __ATOMIC_ACQUIRE);
    if (state < 0) return 0;
    reply[0] = (uint8_t)state;
    orient_stamp(reply + 1);
    return 1;
}
void fuxi_sensors_hid_orientation_replay(void)
{
    const int state = __atomic_load_n(&gOrient, __ATOMIC_ACQUIRE);
    fuxi_sensor_sink sink = __atomic_load_n(&gSink[FUXI_SENSOR_ORIENT], __ATOMIC_ACQUIRE);
    if (state < 0 || !sink) return;
    orient_send(sink, 0);   /* the next report is an edge again */
    orient_report(state);
}
/* USB test verb (fuxi-ctl.py orient N): holds state N against the accelerometer; 7 gives it back. */
void fuxi_sensors_hid_orientation_test(int state)
{
    gOrientForced = 0;
    if (state >= 0 && state <= 6) {fuxi_sensors_hid_orientation(state); gOrientForced = 1;}
}
/* r404: for fuxi-sensord (FuxiSpuClient selector 7). */
void fuxi_sensors_compass_demand(uint32_t interval_us) {if (gDemand) gDemand(FUXI_SENSOR_DEVMOTION, interval_us);}
void fuxi_sensors_light(uint32_t out[2])
{
    out[0] = (uint32_t)(gLast[FUXI_SENSOR_LIGHT][0] > 0 ? gLast[FUXI_SENSOR_LIGHT][0] : 0);
    out[1] = gCount[FUXI_SENSOR_LIGHT];
}
void fuxi_sensors_hid_dispatch_compass(uint64_t timestamp, const uint8_t report[88]) {(void)timestamp; (void)report;}
void fuxi_sensors_hid_counts(uint32_t *dispatched, uint32_t *unbound, uint32_t *restamped)
{
    if (dispatched) *dispatched = gDispatched;
    if (unbound) *unbound = gUnbound;
    if (restamped) *restamped = 0;
}

/* r394: the stock personalities know none of these usages, so nothing turned the reports into events. */
extern const void *sns_hid_kind(unsigned kind);
struct fuxi_hid_kind {uint16_t page, usage; const char *product; uint32_t placement;};
const char *fuxi_sensor_product(int kind)
{
    const struct fuxi_hid_kind *k = kind >= 0 ? (const struct fuxi_hid_kind *)sns_hid_kind((unsigned)kind) : NULL;
    return k ? k->product : "Fuxi ADSP sensor";
}
