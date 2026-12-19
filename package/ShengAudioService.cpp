// SPDX-License-Identifier: BSD-2-Clause-Patent
// The audio service iOS's audio server plug-in opens (hal/ShengAudioPlugIn.c, interface in ShengAudioAbi.h). The service maps the
// control page and the two sample rings that AudioProbe.cpp owns and passes start and stop requests to its thread; the samples
// themselves never pass through here. AudioProbe.cpp registers this file's classes (static initializer taken out of __mod_init_func
// by the build) and starts the service once the speaker path is ready.
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IOLib.h>
#include <kern/clock.h>
#include <kern/task.h>
#include <sys/systm.h>
#include "ShengAudioAbi.h"

extern "C" IOBufferMemoryDescriptor *sheng_audio_memory(uint32_t type);   // retained; null when absent
extern "C" int sheng_audio_request(uint32_t selector);                     // 0 accepted
extern "C" int fuxi_haptics_set(uint32_t amp, uint32_t duration_ms);       // 0 accepted
extern "C" int fuxi_torch_set(int level_pct);                              // 0 accepted
// [0] service state (1 published; negative: the step that failed), [1] opens, [2] closes, [3] requests, [4] refused requests,
// [5] memory maps, [6] AHSFirmwareReadyNotifier state (1 published, negative on failure)
extern "C" {volatile int32_t native_audio_service[10];}
extern "C" vm_offset_t phystokv(uint64_t pa);
extern "C" uint64_t pmap_find_pa(void *pmap, uint64_t va);
// [audio-clock]: the last host clock request: the step it stopped at (0 done, 1 address, 2 prepare, 3 read through the caller, 4 physical
// address, 5 value), the caller's address, the physical address, the value the caller reads (bits).
extern "C" {volatile uint64_t native_audio_clock[4];}
static uint32_t gClockConstPatches = 0;

// Fallback for unscaled 19.2 MHz boots (timebase-hz=0): CoreAudio's host clock constant lives on a read-only __TEXT
// page (shared cache), so patch its physical page once via phystokv() when kernel timebase differs from 24 MHz.
static IOReturn setHostClock(task_t task, uint64_t address) {
    constexpr uint64_t kApple = 0x4176e36000000000ULL;     // 24000000.0
    constexpr uint64_t kAppleInv = 0x3e665e9f80f29212ULL;  // 1.0 / 24000000.0
    constexpr uint64_t kFuxiInv = 0x3e6bf647612f3696ULL;   // 1.0 / 19200000.0
    native_audio_clock[1] = address;
    native_audio_clock[2] = 0;
    native_audio_clock[3] = 0;
    native_audio_clock[0] = 1;
    if ((address & 7) || address < 0x100000000ULL || address >= 0x0001000000000000ULL) return kIOReturnBadArgument;
    IOMemoryDescriptor *memory = IOMemoryDescriptor::withAddressRange(address, 8, kIODirectionOut, task);
    if (!memory) return kIOReturnNoMemory;
    native_audio_clock[0] = 2;
    IOReturn r = memory->prepare();
    if (r != kIOReturnSuccess) {memory->release(); return r;}
    // The physical address from the caller's own page table: the one IOKit gave (getPhysicalSegment) held 0 (i549, i551).
    uint64_t seen = 0;
    native_audio_clock[0] = 3;
    r = copyin(address, &seen, 8) ? kIOReturnNotReadable : kIOReturnNoResources;
    native_audio_clock[3] = seen;
    const uint64_t pa = r == kIOReturnNoResources ? pmap_find_pa(get_task_pmap(task), address) : 0;
    native_audio_clock[2] = pa;
    if (pa) {
        native_audio_clock[0] = 4;
        volatile uint64_t *value = reinterpret_cast<volatile uint64_t *>(phystokv(pa));
        mach_timebase_info_data_t tb;
        clock_timebase_info(&tb);
        // The timer frequency as a double, built from the integer (no floating point here).
        const uint64_t hz = 1000000000ULL * tb.denom / tb.numer;
        const unsigned top = 63 - (unsigned)__builtin_clzll(hz);
        const uint64_t bits = (uint64_t)(1023 + top) << 52 | ((hz << (52 - top)) & ((1ULL << 52) - 1));
        uint64_t target = 0;
        if (seen == kApple || seen == bits) {
            target = bits;
        } else if (hz == 19200000ULL && (seen == kAppleInv || seen == kFuxiInv)) {
            target = kFuxiInv;
        }
        r = kIOReturnUnsupported;
        if (target && *value == seen) {
            native_audio_clock[0] = 5;
            if (*value != target) {
                *value = target;
                __asm__ volatile("dc cvau, %0\ndsb ish\n" :: "r"(value) : "memory");
                const uint32_t n = __atomic_add_fetch(&gClockConstPatches, 1u, __ATOMIC_RELAXED);
                IOLog("[fuxi-audio-clk] const #%u va=%#llx -> %#llx\n", n, (unsigned long long)address, (unsigned long long)target);
            }
            native_audio_clock[0] = 0;
            r = kIOReturnSuccess;
        }
    }
    memory->complete();
    memory->release();
    return r;
}

class ShengAudio : public IOService {
    OSDeclareDefaultStructors(ShengAudio)
public:
    bool startAudio() {
        // iOS's audio server is sandboxed against unknown user clients; the kernel lets these processes open this service.
        setProperty("NativeSandboxGrantProcess", "audiomxd,mediaserverd,SpringBoard");
        setProperty("IOUserClientClass", "ShengAudioUserClient");
        registerService();
        return true;
    }
};
OSDefineMetaClassAndStructors(ShengAudio, IOService)

class ShengAudioUserClient : public IOUserClient {
    OSDeclareDefaultStructors(ShengAudioUserClient)
    task_t owner = nullptr;
public:
    bool initWithTask(task_t task, void *security, UInt32 type, OSDictionary *properties) override {
        if (!IOUserClient::initWithTask(task, security, type, properties)) return false;
        owner = task;
        return true;
    }
    bool start(IOService *provider) override {
        if (!OSDynamicCast(ShengAudio, provider) || !IOUserClient::start(provider)) return false;
        native_audio_service[1] = native_audio_service[1] + 1;
        return true;
    }
    IOReturn clientClose() override {
        // The plug-in's process went away or closed: nothing plays from its rings any more.
        sheng_audio_request(ShengAudioStopOutput);
        sheng_audio_request(ShengAudioStopInput);
        native_audio_service[2] = native_audio_service[2] + 1;
        terminate();
        return kIOReturnSuccess;
    }
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override {
        IOBufferMemoryDescriptor *m = sheng_audio_memory(type);
        if (!m) {native_audio_service[8] = native_audio_service[8] + 1; return kIOReturnBadArgument;}
        *options = 0;
        *memory = m;   // the caller consumes the reference
        native_audio_service[5] = native_audio_service[5] + 1;
        return kIOReturnSuccess;
    }
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *dispatch, OSObject *target,
                            void *reference) override {
        if (selector == ShengAudioSetHostClock && args->scalarInputCount == 1 && !args->structureInputSize)
            return setHostClock(owner, args->scalarInput[0]);
        if (selector == ShengAudioSetHaptic && args->scalarInputCount == 2 && !args->structureInputSize)
            return fuxi_haptics_set((uint32_t)args->scalarInput[0], (uint32_t)args->scalarInput[1]) ? kIOReturnNotReady : kIOReturnSuccess;
        if (selector == 9 && args->scalarInputCount == 1 && !args->structureInputSize)
            return fuxi_torch_set((int)args->scalarInput[0]) ? kIOReturnNotReady : kIOReturnSuccess;
        if (selector > ShengAudioStopInput || args->scalarInputCount || args->structureInputSize) return kIOReturnBadArgument;
        native_audio_service[3] = native_audio_service[3] + 1;
        if (sheng_audio_request(selector)) {native_audio_service[4] = native_audio_service[4] + 1; return kIOReturnNotReady;}
        return kIOReturnSuccess;
    }
};
OSDefineMetaClassAndStructors(ShengAudioUserClient, IOUserClient)

class AHSFirmwareReadyNotifier : public IOService {
    OSDeclareDefaultStructors(AHSFirmwareReadyNotifier)
public:
    bool startNotifier() {
        registerService();
        return true;
    }
};
OSDefineMetaClassAndStructors(AHSFirmwareReadyNotifier, IOService)

// Called by AudioProbe.cpp once the speaker path is ready and this file's classes are registered.
extern "C" void sheng_audio_service_start(void) {
    ShengAudio *audio = OSTypeAlloc(ShengAudio);
    if (!audio || !audio->init() || !audio->attach(IOService::getPlatform())) {
        if (audio) audio->release();
        native_audio_service[0] = -1;
        return;
    }
    if (!audio->start(IOService::getPlatform()) || !audio->startAudio()) {
        native_audio_service[0] = -2;
        audio->detach(IOService::getPlatform());
        audio->release();
        return;
    }
    native_audio_service[0] = 1;
    audio->release();   // the platform's attachment keeps it

    // AudioToolbox's HapticServerManager defers AVHapticServer (com.apple.audio.hapticd) initialization
    // until both vzzz->pact is routed AND an IOKit service of class AHSFirmwareReadyNotifier is present.
    // Publish AHSFirmwareReadyNotifier alongside ShengAudio so haptics and ringtones (FigHapticEngine)
    // do not stall on NSCocoaErrorDomain 4099; PM8550B HAP525_HV serves the Actuator stream.
    AHSFirmwareReadyNotifier *ahs = OSTypeAlloc(AHSFirmwareReadyNotifier);
    if (!ahs || !ahs->init() || !ahs->attach(IOService::getPlatform())) {
        if (ahs) ahs->release();
        native_audio_service[6] = -1;
        return;
    }
    if (!ahs->start(IOService::getPlatform()) || !ahs->startNotifier()) {
        native_audio_service[6] = -2;
        ahs->detach(IOService::getPlatform());
        ahs->release();
        return;
    }
    native_audio_service[6] = 1;
    ahs->release();   // the platform's attachment keeps it
    IOLog("[fuxi-haptics] AHSFirmwareReadyNotifier published\n");
}
