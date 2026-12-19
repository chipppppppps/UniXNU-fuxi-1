// SPDX-License-Identifier: BSD-2-Clause-Patent
// Loads com.apple.iokit.IOHIDFamily, registers NativeHidInput (IOHIDDevice subclass), and publishes
// the Built-In / DisplayIntegrated / PrimaryUsagePage(0x0d) / PrimaryUsage(4) digitizer properties
// expected by iOS 27 backboardd.
#include <IOKit/IOService.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/c++/OSSymbol.h>
#include <libkern/c++/OSIterator.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSKext.h>
#include <libkern/c++/OSUnserialize.h>
#include <libkern/c++/OSSerialize.h>
#include <IOKit/IOCatalogue.h>
extern "C" uint32_t sns_hid_personalities(uint32_t mask, char *out, uint32_t capacity);
#include <kern/thread.h>
#include <pexpert/pexpert.h>
#include <mach/kmod.h>
#include <mach/mach_time.h>

extern kmod_info_t g_kernel_kmod_info;
extern "C" void native_hid_static_init(void) __asm__("__GLOBAL__sub_I_NativeHidInput.cpp");
extern "C" void fuxi_spu_client_static_init(void) __asm__("__GLOBAL__sub_I_FuxiSpuClient.cpp");
extern "C" void fuxi_hid_buttons_static_init(void) __asm__("__GLOBAL__sub_I_FuxiHidButtons.cpp");
extern "C" IOService *native_hid_input_allocate(void);
extern "C" IOService *native_hid_touch_allocate(void);
extern "C" IOService *native_hid_sensor_allocate(int kind);   // NativeHidInput sensor mode (fuxi r353)
extern "C" IOService *fuxi_hid_buttons_allocate(void);
extern "C" void fuxi_buttons_probe(void);
extern "C" void fuxi_backlight_probe(void);
extern "C" void sheng_wifi_probe(void);
extern "C" void fuxi_camera_probe(void);
extern "C" void sheng_bluetooth_probe(void) __attribute__((weak_import));   // BluetoothProbe.cpp, boot-arg bluetooth=1 (round 72)
extern "C" void sheng_adsp_probe(void);   // AdspProbe.cpp, boot-arg adsp=2 (own thread)
extern "C" void fuxi_sensor_probe(void);  // FuxiSensorProbe.cpp
extern "C" void fuxi_sensors_start(void);  // fuxi_sensors.c (fuxi r351: the reference SSC manager; starts FuxiSensorsRpc)
extern "C" void sheng_battery_probe(void);
extern "C" void sheng_audio_probe(void);     // AudioProbe.cpp (iOS 17 fuxi port), after the DSP; audio=0 turns it off

extern "C" {
extern kern_return_t OSKextLoadKextWithIdentifier(const char *);
volatile uint32_t native_hid_stage, native_hid_resource_found;
volatile int native_hid_load_status = -1;
volatile int native_hid_matching_load_status = -1;
volatile uint32_t native_hid_class_sizes[5];
volatile int native_hid_input_meta_status = -1;
volatile uint64_t native_hid_input_object;
volatile uint32_t native_hid_input_events[8];
volatile int native_hid_input_results[8] = {-1, -1, -1, -1, -1, -1, -1, -1};
volatile uint32_t native_hid_input_command;
char native_hid_input_registry[512];
char native_hid_input_props[256];
extern volatile uint32_t native_legacy_transfer_calls;
volatile uint64_t *native_touch_report_ring;
volatile uint32_t native_touch_report_count;

// native_buttons_set_sink is provided by FuxiButtonProbe.cpp (PMIC power/volume keys).

static unsigned autoConfigured, autoFirst, autoCount, autoInterval, autoSent;
static uint64_t autoNext, autoFrequency;
static uint64_t counterNow(void) {uint64_t v; __asm__ volatile("isb\n\tmrs %0, cntpct_el0" : "=r"(v)); return v;}

bool native_hid_input_requested(void) {
    if (native_legacy_transfer_calls < 2) return false;
    if (!autoConfigured) {
        autoConfigured = 1; autoFirst = 0; autoCount = 1; autoInterval = 20;
        PE_parse_boot_argn("offline-hid-auto-home", &autoFirst, sizeof(autoFirst));
        PE_parse_boot_argn("offline-hid-auto-home-count", &autoCount, sizeof(autoCount));
        PE_parse_boot_argn("offline-hid-auto-home-interval", &autoInterval, sizeof(autoInterval));
        if (autoCount > 8) autoCount = 8;
        if (autoInterval < 5) autoInterval = 5;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(autoFrequency));
        if (autoFirst && autoFrequency) autoNext = counterNow() + (uint64_t)autoFirst * autoFrequency;
    }
    if (autoFirst && autoFrequency && autoSent < autoCount && counterNow() >= autoNext) {
        ++autoSent; autoNext += (uint64_t)autoInterval * autoFrequency; return true;
    }
    if (native_hid_input_command != 1) return false;
    native_hid_input_command = 0;
    return true;
}

static void describeInput(IORegistryEntry *entry, unsigned depth, size_t &used) {
    if (depth > 4 || used >= sizeof(native_hid_input_registry) - 64) return;
    int count = snprintf(native_hid_input_registry + used, sizeof(native_hid_input_registry) - used,
        "%u %s [%s]\n", depth, entry->getName(), entry->getMetaClass()->getClassName());
    if (count <= 0 || (size_t)count >= sizeof(native_hid_input_registry) - used) return;
    used += count;
    OSIterator *it = entry->getChildIterator(gIOServicePlane);
    if (!it) return;
    while (OSObject *child = it->getNextObject()) {
        IORegistryEntry *next = OSDynamicCast(IORegistryEntry, child);
        if (next) describeInput(next, depth + 1, used);
    }
    it->release();
}

static IORegistryEntry *findEventDriver(IORegistryEntry *parent, unsigned depth) {
    if (!depth) return nullptr;
    OSIterator *it = parent->getChildIterator(gIOServicePlane);
    if (!it) return nullptr;
    IORegistryEntry *found = nullptr;
    while (OSObject *child = it->getNextObject()) {
        IORegistryEntry *entry = OSDynamicCast(IORegistryEntry, child);
        if (!entry) continue;
        if (entry->metaCast("IOHIDEventDriver")) {found = entry; break;}
        if ((found = findEventDriver(entry, depth - 1))) break;
    }
    it->release();
    return found;
}

// fuxi r398 PROBE: do the orientation (and accelerometer) reports become events, and do they reach a client's queue?
static IOService *gOrientNode, *gAccelNode;
static void sensorEventState(const char *name, IOService *node) {
    IORegistryEntry *driver = node ? findEventDriver(node, 4) : nullptr;
    if (!driver) {printf("[fuxi-orient] %s: no event driver\n", name); return;}
    OSObject *o = driver->copyProperty("DeviceOrientation"), *v = driver->copyProperty("ChildVendorMessage");
    printf("[fuxi-orient] %s %s orientation elements %d vendor child %d\n", name, driver->getMetaClass()->getClassName(), o != nullptr, v != nullptr);
    OSSafeReleaseNULL(o); OSSafeReleaseNULL(v);
    OSIterator *it = driver->getChildIterator(gIOServicePlane);
    if (!it) return;
    while (OSObject *c = it->getNextObject()) {
        IORegistryEntry *e = OSDynamicCast(IORegistryEntry, c);
        if (!e) continue;
        OSObject *who = e->copyProperty("IOUserClientCreator"), *state = e->copyProperty("DebugState");
        OSString *s = OSDynamicCast(OSString, who);
        OSSerialize *text = OSSerialize::withCapacity(1024);
        if (state && text) state->serialize(text);
        printf("[fuxi-orient]   %s by %s: %.600s\n", e->getMetaClass()->getClassName(), s ? s->getCStringNoCopy() : "?", state && text ? text->text() : "no state");
        OSSafeReleaseNULL(text); OSSafeReleaseNULL(who); OSSafeReleaseNULL(state);
    }
    it->release();
}
extern "C" void fuxi_orientation_probe(void) {sensorEventState("orient", gOrientNode); sensorEventState("accel", gAccelNode);}

static bool hasDigitizerPair(IORegistryEntry *driver) {
    OSObject *pageValue = driver->copyProperty("PrimaryUsagePage");
    OSObject *usageValue = driver->copyProperty("PrimaryUsage");
    OSNumber *page = OSDynamicCast(OSNumber, pageValue);
    OSNumber *usage = OSDynamicCast(OSNumber, usageValue);
    bool paired = page && usage && page->unsigned32BitValue() == 0x0d && usage->unsigned32BitValue() == 4;
    OSSafeReleaseNULL(usageValue);
    OSSafeReleaseNULL(pageValue);
    return paired;
}

static void publishDigitizer(IORegistryEntry *driver) {
    driver->setProperty("Built-In", kOSBooleanTrue);
    driver->setProperty("DisplayIntegrated", kOSBooleanTrue);
    driver->setProperty("PrimaryUsagePage", (unsigned long long)0x0d, 32);
    driver->setProperty("PrimaryUsage", (unsigned long long)4, 32);
    if (IORegistryEntry *interface = driver->getParentEntry(gIOServicePlane)) {
        interface->setProperty("Built-In", kOSBooleanTrue);
        interface->setProperty("DisplayIntegrated", kOSBooleanTrue);
        interface->setProperty("PrimaryUsagePage", (unsigned long long)0x0d, 32);
        interface->setProperty("PrimaryUsage", (unsigned long long)4, 32);
    }
}

static void digitizerPairGuard(void *context, wait_result_t) {
    IORegistryEntry *device = static_cast<IORegistryEntry *>(context);
    unsigned stopAt = 180000;
    for (unsigned ms = 0; ms < stopAt; ms += 2) {
        if (IORegistryEntry *driver = findEventDriver(device, 4)) {
            if (device->getProperty("Built-In") && !hasDigitizerPair(driver)) {
                publishDigitizer(driver);
                printf("[fuxi-hid] digitizer usage pair (0x0d,4) published on %s at +%u ms\n",
                       driver->getMetaClass()->getClassName(), ms);
            }
            IOService *service = OSDynamicCast(IOService, driver);
            if (stopAt == 180000 && service && (service->getState() & kIOServiceRegisteredState) && ms + 10000 < stopAt)
                stopAt = ms + 10000;
        }
        IOSleep(2);
    }
}

__attribute__((noinline)) void native_hid_live_checkpoint(IOService *device) {
    size_t used = 0;
    native_hid_input_registry[0] = 0;
    describeInput(device, 0, used);
    if (IORegistryEntry *driver = findEventDriver(device, 4)) {
        static IORegistryEntry *publishedFor;
        if (device->getProperty("Built-In") && (publishedFor != driver || !hasDigitizerPair(driver))) {
            publishedFor = driver;
            publishDigitizer(driver);
        }
    }
    __asm__ volatile("" ::: "memory");
}

void native_hid_input_observed(unsigned event, int result) {
    if (event < 8) {
        native_hid_input_events[event] = native_hid_input_events[event] + 1;
        native_hid_input_results[event] = result;
    }
    if (event == 6 && native_touch_report_ring) {
        const uint32_t n = native_touch_report_count;
        native_touch_report_ring[n & 65535] = mach_absolute_time();
        native_touch_report_count = n + 1;
    }
}

__attribute__((noinline)) void native_hid_checkpoint(void) {__asm__ volatile("" ::: "memory");}

void native_hid_input_probe(void) {
    unsigned enabled = 0;
    if (!PE_parse_boot_argn("offline-hid-input", &enabled, sizeof(enabled)) || enabled != 1) return;
    if (native_hid_stage) return;
    native_hid_stage = 1;
    fuxi_buttons_probe();  // PMIC power/volume keys -> report 2 (buttons=1), see FuxiButtonProbe.cpp
    fuxi_backlight_probe();  // DSI DCS panel brightness service (backlight=1), see FuxiBacklight.cpp
    sheng_wifi_probe();
    fuxi_camera_probe();
    if (sheng_bluetooth_probe) sheng_bluetooth_probe();
    sheng_adsp_probe();
    fuxi_sensors_start();   // fuxi r351: sensors (SSC over QRTR + the sensors PD file service)
    // fuxi_sensor_probe(); // round 214: off again (hangs on the first reverse-RPC reply, see round 212/213)
    sheng_battery_probe();
    sheng_audio_probe();
    native_hid_load_status = OSKextLoadKextWithIdentifier("com.apple.iokit.IOHIDFamily");
    if (!native_hid_load_status)
        native_hid_matching_load_status = OSKext::loadKextWithIdentifier("com.apple.iokit.IOHIDEventDriver",
            true, false, kOSKextExcludeNone, kOSKextExcludeNone, nullptr);
    native_hid_stage = 2;
    const char *names[] = {"IOHIDUserDevice", "IOHIDEventDriver", "IOHIDEventService", "IOHIDResourceDeviceUserClient", "IOHIDDevice"};
    for (unsigned i = 0; i < 5; ++i) {
        const OSSymbol *name = OSSymbol::withCString(names[i]);
        const OSMetaClass *meta = name ? OSMetaClass::getMetaClassWithName(name) : nullptr;
        if (meta) native_hid_class_sizes[i] = meta->getClassSize();
        OSSafeReleaseNULL(name);
    }
    bool started = false;
    bool btnStarted = false;
    int btnMetaStatus = -1;
    if (native_hid_load_status == 0) {
        if (native_hid_class_sizes[2] == 0xc8) {
            if (void *btnHandle = OSMetaClass::preModLoad(g_kernel_kmod_info.name)) {
                fuxi_hid_buttons_static_init();
                btnMetaStatus = OSMetaClass::postModLoad(btnHandle);
                if (!btnMetaStatus) {
                    IOService *platform = IOService::getPlatform();
                    IOService *buttons = fuxi_hid_buttons_allocate();
                    bool btnValid = buttons && buttons->metaCast("IOHIDEventService") && buttons->init();
                    bool btnAttached = btnValid && platform && buttons->attach(platform);
                    btnStarted = btnAttached && buttons->start(platform);
                    if (!btnStarted && buttons) {
                        if (btnAttached) buttons->detach(platform);
                        OSSafeReleaseNULL(buttons);
                    }
                }
            }
        }
        OSDictionary *match = IOService::serviceMatching("IOHIDResource");
        IOService *resource = match ? IOService::waitForMatchingService(match, 5000000000ULL) : nullptr;
        native_hid_resource_found = resource != nullptr;
        unsigned sendHome = 0;
        PE_parse_boot_argn("offline-hid-home", &sendHome, sizeof(sendHome));
        if (resource && sendHome == 1 && native_hid_class_sizes[4] == 208) {
            void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
            if (handle) {
                native_hid_static_init();
                fuxi_spu_client_static_init();   // fuxi r392: the orientation device's user client
                native_hid_input_meta_status = OSMetaClass::postModLoad(handle);
                if (!native_hid_input_meta_status) {
                    IOService *device = native_hid_input_allocate();
                    native_hid_input_object = (uintptr_t)device;
                    bool valid = device && device->metaCast("IOHIDDevice") && device->init();
                    native_hid_input_observed(0, valid ? 0 : kIOReturnError);
                    bool attached = valid && device->attach(resource);
                    native_hid_input_observed(1, attached ? 0 : kIOReturnError);
                    started = attached && device->start(resource);
                    if (!started) {
                        native_hid_input_observed(7, kIOReturnError);
                        if (attached) device->detach(resource);
                        OSSafeReleaseNULL(device);
                        native_hid_input_object = 0;
                    } else {
                        thread_t guard = nullptr;
                        if (kernel_thread_start(digitizerPairGuard, device, &guard) == KERN_SUCCESS)
                            thread_deallocate(guard);
                    }
                    unsigned touchHid = 0, split = 0;
                    PE_parse_boot_argn("touch-split", &split, sizeof(split));
                    if (started && split == 1 && PE_parse_boot_argn("touch-hid", &touchHid, sizeof(touchHid)) && touchHid == 1) {
                        IOService *touch = native_hid_touch_allocate();
                        bool touchStarted = touch && touch->metaCast("IOHIDDevice") && touch->init() &&
                                            touch->attach(resource) && touch->start(resource);
                        if (!touchStarted && touch) {touch->detach(resource); OSSafeReleaseNULL(touch);}
                    }
                    // fuxi r353: one virtual HID device per ADSP sensor (accel, gyro, mag, proximity); FuxiSensorsHidLog.c feeds them
                    // fuxi r394: personalities matching IOHIDEventDriver to the sensor usages (the stock ones cover none of them)
                    if (char *xml = (char *)IOMallocData(8192)) {
                        OSString *err = nullptr;
                        OSObject *o = sns_hid_personalities(0x57, xml, 8192) ? OSUnserializeXML(xml, &err) : nullptr;
                        OSArray *a = OSDynamicCast(OSArray, o);
                        const bool added = a && gIOCatalogue->addDrivers(a, true);
                        printf("[fuxi-hid] sensor personalities %u added %d %s\n", a ? a->getCount() : 0, added, err ? err->getCStringNoCopy() : "");
                        OSSafeReleaseNULL(o); OSSafeReleaseNULL(err);
                        IOFreeData(xml, 8192);
                    }
                    IOService *sensorNodes[5] = {}; unsigned sensorIndex = 0;
                    static const int kSensorKinds[] = {0, 1, 2, 4, 6};   // r392: 6 orientation
                    unsigned sensorsUp = 0;
                    for (int kind : kSensorKinds) {
                        IOService *s = native_hid_sensor_allocate(kind);
                        bool ok = s && s->metaCast("IOHIDDevice") && s->init() && s->attach(resource) && s->start(resource);
                        if (ok) {sensorsUp |= 1u << kind; sensorNodes[sensorIndex++] = s; if (kind == 6) gOrientNode = s; if (!kind) gAccelNode = s;}
                        else if (s) {s->detach(resource); OSSafeReleaseNULL(s);}
                    }
                    printf("[fuxi-hid] sensor devices %#x\n", sensorsUp);
                    IOSleep(1000);
                    for (unsigned i = 0; i < sensorIndex; ++i)
                        printf("[fuxi-hid] sensor %u event driver %d\n", i, findEventDriver(sensorNodes[i], 4) != nullptr);
                }
            }
        }
        OSSafeReleaseNULL(resource);
        OSSafeReleaseNULL(match);
    }
    native_hid_stage = 3;
    printf("[fuxi-hid] load=%d evt=%d res=%u devSize=%u evtSvcSize=%u meta=%d started=%u btnMeta=%d btnStarted=%u\n",
           native_hid_load_status, native_hid_matching_load_status, native_hid_resource_found,
           native_hid_class_sizes[4], native_hid_class_sizes[2], native_hid_input_meta_status,
           started ? 1u : 0u, btnMetaStatus, btnStarted ? 1u : 0u);
    native_hid_checkpoint();
}
}
