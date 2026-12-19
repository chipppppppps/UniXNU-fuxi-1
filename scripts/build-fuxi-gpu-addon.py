#!/usr/bin/env python3
"""Build NativeAdrenoMetal (Turnip Darwin + metal2vulkan) GPU addon and owner trust bundle for fuxi iOS 27.

Reuses UniXNU/scripts/build-boot-runtime.py's exact plugin build, addon packaging, and codesign
CDHash verification without requiring a decrypted OS DMG mount.
"""
import argparse
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def adapt_fuxi_plugin(source):
    # Include <mach-o/loader.h> for QuartzCore __TEXT,__text scanning in backboardd.
    dlfcn_inc = '#include <dlfcn.h>'
    if source.count(dlfcn_inc) != 1:
        raise SystemExit('Cannot locate <dlfcn.h> include in NativeAdrenoMetalPlugin.mm')
    source = source.replace(dlfcn_inc, dlfcn_inc + '\n#include <mach-o/loader.h>', 1)

    # Dynamic V57AP (iOS 27) fb-bgra=1 helper: locate IOMFBDisplay::framebuffer_pixel_format's
    # CADeviceIsVirtualized branch inside QuartzCore's __TEXT,__text without hardcoding J820AP
    # addresses, and fail closed unless exactly one candidate matches.
    patch_fn_anchor = '[[maybe_unused]] static unsigned patchFramebufferBranch(uintptr_t site) {'
    if source.count(patch_fn_anchor) != 1:
        raise SystemExit('Cannot locate patchFramebufferBranch in NativeAdrenoMetalPlugin.mm')
    fuxi_bgra_helper = r'''[[maybe_unused]] static bool fuxiHasFourCC(const uint32_t *insns, size_t lo, size_t hi, uint32_t fourcc) {
    const uint32_t lo16 = fourcc & 0xffffu, hi16 = (fourcc >> 16) & 0xffffu;
    const uint32_t movzLo = 0x52800000u | (lo16 << 5), movkHi = 0x72a00000u | (hi16 << 5);
    const uint32_t movzHi = 0x52a00000u | (hi16 << 5), movkLo = 0x72800000u | (lo16 << 5);
    for (size_t i = lo; i + 1 < hi; ++i) {
        const uint32_t a = insns[i], b = insns[i + 1];
        const uint32_t rd = a & 31u;
        if ((a & 0xffffffe0u) == movzLo && (b & 0xffffffe0u) == movkHi && (b & 31u) == rd) return true;
        if ((a & 0xffffffe0u) == movzHi && (b & 0xffffffe0u) == movkLo && (b & 31u) == rd) return true;
        // Also allow 1 intervening instruction between movz and movk.
        if (i + 2 < hi) {
            const uint32_t c = insns[i + 2];
            if ((a & 0xffffffe0u) == movzLo && (c & 0xffffffe0u) == movkHi && (c & 31u) == rd) return true;
            if ((a & 0xffffffe0u) == movzHi && (c & 0xffffffe0u) == movkLo && (c & 31u) == rd) return true;
        }
    }
    return false;
}
[[maybe_unused]] static unsigned patchFuxiFramebufferBranch(Gpu &gpu, void *caStartSym) {
    if (!caStartSym) return 0x6E40;
#if __has_feature(ptrauth_calls)
    void *rawSym = ptrauth_strip(caStartSym, ptrauth_key_function_pointer);
#else
    void *rawSym = caStartSym;
#endif
    Dl_info dli = {};
    if (!dladdr(rawSym, &dli) || !dli.dli_fbase) return 0x6E40;
    const auto *mh = reinterpret_cast<const struct mach_header_64 *>(dli.dli_fbase);
    if (mh->magic != MH_MAGIC_64) return 0x6E40;
    const uint8_t *cmdPtr = reinterpret_cast<const uint8_t *>(mh + 1);
    intptr_t slide = 0;
    uintptr_t textStart = 0;
    size_t textSize = 0;
    for (uint32_t c = 0; c < mh->ncmds; ++c) {
        const auto *lc = reinterpret_cast<const struct load_command *>(cmdPtr);
        if (lc->cmd == LC_SEGMENT_64) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(lc);
            if (!strncmp(seg->segname, "__TEXT", 16)) {
                slide = reinterpret_cast<intptr_t>(mh) - static_cast<intptr_t>(seg->vmaddr);
                const auto *secs = reinterpret_cast<const struct section_64 *>(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; ++s) {
                    if (!strncmp(secs[s].sectname, "__text", 16)) {
                        textStart = static_cast<uintptr_t>(static_cast<intptr_t>(secs[s].addr) + slide);
                        textSize = static_cast<size_t>(secs[s].size);
                        break;
                    }
                }
                break;
            }
        }
        cmdPtr += lc->cmdsize;
    }
    const uintptr_t symAddr = reinterpret_cast<uintptr_t>(rawSym);
    if (!textStart || textSize < 4096 || symAddr < textStart || symAddr >= textStart + textSize) return 0x6E40;
    const auto *insns = reinterpret_cast<const uint32_t *>(textStart);
    const size_t count = textSize / 4;
    uintptr_t foundSite = 0;
    uint32_t foundWord = 0;
    unsigned foundCount = 0;
    auto scan = [&](bool strict) {
        foundSite = 0; foundWord = 0; foundCount = 0;
        for (size_t i = 8; i + 8 < count; ++i) {
            const uint32_t w = insns[i];
            if (strict) {
                if (w != 0x37000608u) continue;
            } else {
                if ((w & 0xfff80000u) != 0x37000000u) continue;
                const uint32_t imm14 = (w >> 5) & 0x3fffu;
                if (imm14 == 0 || imm14 >= 0x100u) continue;
            }
            const uint32_t rt = w & 31u;
            bool hasLdrb = false;
            for (size_t back = 1; back <= 6 && !hasLdrb; ++back) {
                const uint32_t p = insns[i - back];
                // ldrb wRt, [xRn, #imm12]
                if ((p & 0xffc0001fu) == (0x39400000u | rt)) {
                    const uint32_t rn = (p >> 5) & 31u;
                    for (size_t b2 = back + 1; b2 <= back + 8 && b2 <= i; ++b2) {
                        const uint32_t q = insns[i - b2];
                        // adrp xRn, #page
                        if ((q & 0x9f00001fu) == (0x90000000u | rn)) { hasLdrb = true; break; }
                    }
                }
            }
            if (!hasLdrb) continue;
            const size_t lo = i > 256 ? i - 256 : 0;
            const size_t hi = (i + 256 < count) ? i + 256 : count;
            if (!fuxiHasFourCC(insns, lo, hi, 0x52476841u)) continue; // 'RGhA'
            if (!fuxiHasFourCC(insns, lo, hi, 0x42475241u) && !fuxiHasFourCC(insns, lo, hi, 0x26424741u)) continue; // 'BGRA' or '&BGA'
            foundSite = textStart + i * 4;
            foundWord = w;
            ++foundCount;
        }
    };
    scan(true);
    if (foundCount != 1) scan(false);
    if (foundCount != 1) {
        os_log_error(OS_LOG_DEFAULT, "fuxi fb-bgra scan: matches=%u (expected 1)", foundCount);
        return 0x6E41;
    }
    const uint64_t unslid = static_cast<uint64_t>(static_cast<intptr_t>(foundSite) - slide);
    if (foundWord == 0xd503201fu) return 0x6E42;
    const vm_address_t page = foundSite & ~(uintptr_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) return 0x6E51;
    const uint32_t nop = 0xd503201fu;
    const bool wrote = vm_write(mach_task_self(), foundSite, (vm_offset_t)&nop, sizeof nop) == KERN_SUCCESS;
    const bool restored = vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS;
    sys_icache_invalidate((void *)foundSite, sizeof nop);
    os_log_error(OS_LOG_DEFAULT, "fuxi fb-bgra patched unslid=0x%llx word=0x%08x wrote=%d rest=%d",
                 (unsigned long long)unslid, foundWord, wrote ? 1 : 0, restored ? 1 : 0);
    if (!wrote) return 0x6E52;
    if (!restored) return 0x6E53;
    char msg[64];
    snprintf(msg, sizeof msg, "BGRA %llx %08x", (unsigned long long)unslid, foundWord);
    streamText(gpu, msg);
    return 0x6E42;
}
'''
    source = source.replace(patch_fn_anchor, fuxi_bgra_helper + patch_fn_anchor, 1)

    # Match the service published by GpuPowerProbe, including when other
    # IOAcceleratorES providers are present in the iOS registry.
    service_selection = '        setenv("TU_DARWIN_SERVICE", "AGXAccelerator", 1);'
    if source.count(service_selection) != 1:
        raise SystemExit('Cannot locate the AdrenoMetal Turnip service selection')
    entry = '        if (!nativeIsRenderServer()) return device = clientDevice(port);'
    if source.count(entry) != 1:
        raise SystemExit('Cannot locate the AdrenoMetal render-server initialization')
    source = source.replace(entry, service_selection + '\n' + entry, 1)

    # Capture the error from the actual attempt. A skipped directory or an
    # Objective-C exception does not set the bridge's thread-local error.
    order = '        static const unsigned order[] = {6, 5, 4, 0, 1, 2, 3};'
    attempt = '                device = native_bridge_metal_open(turnip, candidates[i], registryID, nullptr);'
    caught = '            } @catch (NSException *exception) {\n                device = nil;'
    for anchor, addition in (
        (order, '\n        std::string publishError = "no writable cache directory";'),
        (attempt, '\n                if (!device) publishError = nmb_last_error();'),
        (caught, '\n                publishError = exception.name.UTF8String ?: "Objective-C exception";'),
    ):
        if source.count(anchor) != 1:
            raise SystemExit('Cannot locate the AdrenoMetal render-server cache attempt')
        source = source.replace(anchor, anchor + addition, 1)

    old_report = (
        '            char text[64];\n'
        '            snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());\n'
        '            streamText(*gpu, text);'
    )
    # The marker stream fits 63 characters, including the PID and phase.
    new_report = r'''            const char *reason = publishError.c_str();
            const int pid = getpid();
            os_log_error(OS_LOG_DEFAULT, "NativeAdrenoMetal publish pid=%d: %{public}s", pid, reason);
            constexpr char prefix[] = "no bundled Vulkan device meets the runtime contract: ";
            if (!strncmp(reason, prefix, sizeof(prefix) - 1)) reason += sizeof(prefix) - 1;
            constexpr char enumerate[] = "vkEnumeratePhysicalDevices";
            const char *call = strstr(reason, enumerate);
            if (call) {
                reason = call + sizeof(enumerate) - 1;
                reason += strspn(reason, "\" ,:");
            }
            if (!*reason) reason = "no further detail";
            const char *phase = call ? "ENUM " : "";
            char text[64];
            if (snprintf(text, sizeof text, "PUB %d %s%s", pid, phase, reason) >= int(sizeof text))
                snprintf(text, sizeof text, "PUB %d %s%.8s..%.33s", pid, phase, reason, reason + strlen(reason) - 33);
            streamText(*gpu, text);'''
    if source.count(old_report) != 1:
        raise SystemExit('Cannot locate the AdrenoMetal device-open failure report')
    source = source.replace(old_report, new_report, 1)

    # fuxi panel brightness (docs/zh/porting/display.md, "iPadOS 27 virtual platform"): the board sets ADT vmm-present, so CoreBrightness
    # in backboardd picks VMBLControl, which drops every brightness request. UniXNU scripts/appsync/BacklightMode.m makes initBLControl:
    # take the physical mode (1 instead of 3); fuxi loads no AppSync, and this plugin already runs in backboardd, so the same swizzle
    # goes here. Inactive unless the method has the ABI BacklightMode.m expects.
    source += r'''
#include <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>
static BOOL (*fuxiOriginalInitBLControl)(id, SEL, long long);
static BOOL fuxiInitBLControl(id self, SEL command, long long mode) {
    return fuxiOriginalInitBLControl(self, command, mode == 3 ? 1 : mode);
}
__attribute__((constructor)) static void fuxiBacklightMode(void) {
    if (strcmp(getprogname(), "backboardd")) return;
    @autoreleasepool {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        Method method = class_getInstanceMethod(objc_getClass("BrightnessSystemInternal"), sel_registerName("initBLControl:"));
        char type[16] = "";
        if (method) method_getArgumentType(method, 2, type, sizeof(type));
        if (!method || method_getNumberOfArguments(method) != 3 || !type[0] || !strchr("qQlL", type[0])) {
            NSLog(@"[fuxi backlight] initBLControl: ABI mismatch; inactive");
            return;
        }
        fuxiOriginalInitBLControl = (BOOL (*)(id, SEL, long long))method_setImplementation(method, (IMP)fuxiInitBLControl);
        NSLog(@"[fuxi backlight] physical brightness control selected");
    }
}
'''
    # fuxi status bar: V57AP is an island phone, so StatusKitUI (SpringBoard) and UIKit (apps) pick a DynamicSplit provider laid out
    # around the island of a 1206-pixel-wide screen; on this 1080x2400 panel only the battery shows. Both frameworks carry Split1080,
    # the provider of 1080-pixel-wide notch screens: when the chosen class is a DynamicSplit one or the Fallback, use that instead.
    source += r'''
static char fuxiChosenProvider[48] = "none";
static char fuxiLiveProvider[40] = "none";
static Class (*fuxiOriginalSTUIProvider)(id, SEL);
static Class (*fuxiOriginalUIKitProvider)(id, SEL);
static Class fuxiPreferredSplitClass(const char *primary, const char *fallback) {
    Class c = objc_getClass(primary);
    return c ? c : objc_getClass(fallback);
}
static Class fuxiPickProvider(Class chosen, const char *split1125, const char *split1080) {
    const char *name = chosen ? class_getName(chosen) : "";
    const char *tail = strstr(name, "Provider_");
    strlcpy(fuxiChosenProvider, tail ? tail + 9 : name, sizeof fuxiChosenProvider);
    if (strstr(name, "DynamicSplit") || strstr(name, "Fallback")) {
        Class replacement = fuxiPreferredSplitClass(split1125, split1080);
        if (replacement) return replacement;
    }
    return chosen;
}
static Class fuxiSTUIProvider(id self, SEL command) {
    return fuxiPickProvider(fuxiOriginalSTUIProvider(self, command),
                            "STUIStatusBarVisualProvider_Split1125",
                            "STUIStatusBarVisualProvider_Split1080");
}
static Class fuxiUIKitProvider(id self, SEL command) {
    return fuxiPickProvider(fuxiOriginalUIKitProvider(self, command),
                            "_UIStatusBarVisualProvider_Split1125",
                            "_UIStatusBarVisualProvider_Split1080");
}
// Status bars made before this plugin loaded keep the provider they picked: on their next layout, one whose provider is a DynamicSplit
// or the Fallback is reset once (resetVisualProvider asks _visualProviderClass again, now hooked).
static void (*fuxiOriginalSTUILayout)(id, SEL);
static void (*fuxiOriginalUIKitLayout)(id, SEL);
static char fuxiResetKey;
static void fuxiResetIfNeeded(id self) {
    {
        id live = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("visualProvider"));
        const char *n = live ? object_getClassName(live) : "nil";
        const char *t = strstr(n, "Provider_");
        strlcpy(fuxiLiveProvider, t ? t + 9 : n, sizeof fuxiLiveProvider);
    }
    if (objc_getAssociatedObject(self, &fuxiResetKey)) return;
    objc_setAssociatedObject(self, &fuxiResetKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id provider = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("visualProvider"));
    const char *name = provider ? object_getClassName(provider) : "";
    const char *tail = strstr(name, "Provider_");
    strlcpy(fuxiChosenProvider, tail ? tail + 9 : name, sizeof fuxiChosenProvider);
    if ((strstr(name, "DynamicSplit") || strstr(name, "Fallback")) && [self respondsToSelector:sel_registerName("resetVisualProvider")])
        ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("resetVisualProvider"));
}
// Round 16+: on this rounded-corner punch-hole panel, nudge leading/trailing regions inward and slightly down so time and
// battery/Wi-Fi clear the corner radius without crowding the center punch-hole (gentler on 375pt Split1125 canvas).
static int fuxiNudged;
static void fuxiNudgeRegions(id bar) {
    SEL regionsSel = sel_registerName("regions");
    if (![bar respondsToSelector:regionsSel]) return;
    double barW = 0;
    if ([bar respondsToSelector:@selector(bounds)]) {
        CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(bar, @selector(bounds));
        barW = b.size.width;
    }
    const double magX = (barW >= 370.0) ? 12.0 : 18.0;
    const double magY = (barW >= 370.0) ? 6.0 : 7.0;
    id regions = ((id (*)(id, SEL))objc_msgSend)(bar, regionsSel);
    NSArray *list = [regions isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)regions allValues] :
                    [regions isKindOfClass:[NSArray class]] ? (NSArray *)regions : nil;
    for (id region in list) {
        if (![region respondsToSelector:@selector(identifier)] || ![region respondsToSelector:sel_registerName("contentView")]) continue;
        id ident = ((id (*)(id, SEL))objc_msgSend)(region, @selector(identifier));
        if (![ident isKindOfClass:[NSString class]]) continue;
        NSString *name = [(NSString *)ident lowercaseString];
        double dx = 0;
        if ([name containsString:@"leading"]) dx = magX;
        else if ([name containsString:@"trailing"]) dx = -magX;
        else continue;
        id view = ((id (*)(id, SEL))objc_msgSend)(region, sel_registerName("contentView"));
        Class viewClass = objc_getClass("UIView");
        SEL setTransform = sel_registerName("setTransform:");
        if (!view || !viewClass || ![view isKindOfClass:viewClass] || ![view respondsToSelector:setTransform]) continue;
        struct FuxiAffine { double a, b, c, d, tx, ty; } move = {1, 0, 0, 1, dx, magY};
        ((void (*)(id, SEL, struct FuxiAffine))objc_msgSend)(view, setTransform, move);
        ++fuxiNudged;
    }
}
static void fuxiSTUILayout(id self, SEL command) {
    fuxiResetIfNeeded(self);
    fuxiOriginalSTUILayout(self, command);
    fuxiNudgeRegions(self);
}
static void fuxiUIKitLayout(id self, SEL command) {
    fuxiResetIfNeeded(self);
    fuxiOriginalUIKitLayout(self, command);
    fuxiNudgeRegions(self);
}
// The provider class is picked in two steps: the status bar's _visualProviderClass gives a family (iOS, Phone, Split, DynamicSplit),
// then the family's +visualProviderSubclassForScreen:visualProviderInfo: picks one for the screen. Each family's class method is
// wrapped: a Fallback or DynamicSplit answer becomes Split1125 (preferred for 375pt canvas) or Split1080.
static int fuxiSubclassHooks;
static void fuxiHookSubclassPicker(const char *family, const char *split1125, const char *split1080) {
    Class meta = objc_getMetaClass(family);
    SEL picker = sel_registerName("visualProviderSubclassForScreen:visualProviderInfo:");
    Method m = meta ? class_getInstanceMethod(meta, picker) : NULL;
    if (!m || method_getImplementation(m) == NULL) return;
    // Only a method this class itself defines (not inherited) is wrapped, once.
    unsigned count = 0; BOOL own = NO;
    Method *list = class_copyMethodList(meta, &count);
    for (unsigned i = 0; i < count; ++i) if (list[i] == m) own = YES;
    free(list);
    if (!own) return;
    typedef Class (*Picker)(id, SEL, id, id);
    __block Picker original = (Picker)method_getImplementation(m);
    const char *primary = split1125;
    const char *fallback = split1080;
    IMP wrapped = imp_implementationWithBlock(^Class(id cls, id screen, id info) {
        Class chosen = original(cls, picker, screen, info);
        const char *name = chosen ? class_getName(chosen) : "";
        const char *tail = strstr(name, "Provider_");
        strlcpy(fuxiChosenProvider, tail ? tail + 9 : name, sizeof fuxiChosenProvider);
        if (strstr(name, "Fallback") || strstr(name, "DynamicSplit")) {
            Class replacement = fuxiPreferredSplitClass(primary, fallback);
            if (replacement) return replacement;
        }
        return chosen;
    });
    if (method_setImplementation(m, wrapped)) ++fuxiSubclassHooks;
}
// Whatever path picks the Fallback, its instances are made by +allocWithZone:; that answer becomes a Split1125/Split1080 instance.
static int fuxiAllocSwaps;
static void fuxiHookFallbackAlloc(const char *fallback, const char *split1125, const char *split1080) {
    Class meta = objc_getMetaClass(fallback);
    Class target = fuxiPreferredSplitClass(split1125, split1080);
    if (!meta || !target) return;
    SEL sel = sel_registerName("allocWithZone:");
    IMP swap = imp_implementationWithBlock(^id(id cls, void *zone) {
        (void)cls;
        ++fuxiAllocSwaps;
        return ((id (*)(id, SEL, void *))objc_msgSend)((id)target, sel, zone);
    });
    Method m = class_getInstanceMethod(meta, sel);
    if (m && !class_addMethod(meta, sel, swap, method_getTypeEncoding(m))) {
        unsigned count = 0; BOOL own = NO;
        Method *list = class_copyMethodList(meta, &count);
        for (unsigned i = 0; i < count; ++i) if (list[i] == m) own = YES;
        free(list);
        if (own) method_setImplementation(m, swap);
    }
}
// Round 14+: inspect the active Split provider's notch/bar geometry for diagnostics.
static double fuxiNotchW = -1, fuxiNotchH = -1, fuxiBarH = -1, fuxiLead = -1;
static void fuxiHookSplitGeometry(const char *name) {
    Class meta = objc_getMetaClass(name);
    if (!meta) return;
    SEL notch = sel_registerName("notchSize"), height = sel_registerName("height");
    Method mn = class_getInstanceMethod(meta, notch), mh = class_getInstanceMethod(meta, height);
    Method ml = class_getInstanceMethod(meta, sel_registerName("leadingCenteringOffset"));
    if (ml) fuxiLead = ((double (*)(id, SEL))method_getImplementation(ml))((id)objc_getClass(name), sel_registerName("leadingCenteringOffset"));
    if (mn) {
        __block CGSize (*original)(id, SEL) = (CGSize (*)(id, SEL))method_getImplementation(mn);
        method_setImplementation(mn, imp_implementationWithBlock(^CGSize(id cls) {
            CGSize size = original(cls, notch);
            fuxiNotchW = size.width; fuxiNotchH = size.height;
            return size;
        }));
    }
    if (mh) {
        __block CGFloat (*original)(id, SEL) = (CGFloat (*)(id, SEL))method_getImplementation(mh);
        method_setImplementation(mh, imp_implementationWithBlock(^CGFloat(id cls) {
            CGFloat value = original(cls, height);
            fuxiBarH = value;
            return value;
        }));
    }
}
static void fuxiHookStatusBars(void) {
    static BOOL allocHooked;
    static BOOL geometryHooked;
    if (!geometryHooked && (objc_getClass("STUIStatusBarVisualProvider_Split1125") || objc_getClass("STUIStatusBarVisualProvider_Split1080"))) {
        geometryHooked = YES;
        fuxiHookSplitGeometry("STUIStatusBarVisualProvider_Split1125");
        fuxiHookSplitGeometry("_UIStatusBarVisualProvider_Split1125");
        fuxiHookSplitGeometry("STUIStatusBarVisualProvider_Split1080");
        fuxiHookSplitGeometry("_UIStatusBarVisualProvider_Split1080");
    }
    if (!allocHooked && objc_getClass("STUIStatusBarVisualProvider_Fallback")) {
        allocHooked = YES;
        fuxiHookFallbackAlloc("STUIStatusBarVisualProvider_Fallback", "STUIStatusBarVisualProvider_Split1125", "STUIStatusBarVisualProvider_Split1080");
        fuxiHookFallbackAlloc("_UIStatusBarVisualProvider_Fallback", "_UIStatusBarVisualProvider_Split1125", "_UIStatusBarVisualProvider_Split1080");
    }
    if (!fuxiSubclassHooks) {
        static const char *const stui[] = {"STUIStatusBarVisualProvider_iOS", "STUIStatusBarVisualProvider_Phone",
                                           "STUIStatusBarVisualProvider_Split", "STUIStatusBarVisualProvider_DynamicSplit"};
        static const char *const uikit[] = {"_UIStatusBarVisualProvider_iOS", "_UIStatusBarVisualProvider_Phone",
                                            "_UIStatusBarVisualProvider_Split", "_UIStatusBarVisualProvider_DynamicSplit"};
        for (unsigned i = 0; i < 4; ++i) {
            fuxiHookSubclassPicker(stui[i], "STUIStatusBarVisualProvider_Split1125", "STUIStatusBarVisualProvider_Split1080");
            fuxiHookSubclassPicker(uikit[i], "_UIStatusBarVisualProvider_Split1125", "_UIStatusBarVisualProvider_Split1080");
        }
    }
    SEL layout = sel_registerName("layoutSubviews");
    if (!fuxiOriginalSTUILayout && objc_getClass("STUIStatusBar")) {
        Class c = objc_getClass("STUIStatusBar");
        Method m = class_getInstanceMethod(c, layout);
        if (m) {
            if (class_addMethod(c, layout, (IMP)fuxiSTUILayout, method_getTypeEncoding(m))) fuxiOriginalSTUILayout = (void (*)(id, SEL))method_getImplementation(m);
            else fuxiOriginalSTUILayout = (void (*)(id, SEL))method_setImplementation(m, (IMP)fuxiSTUILayout);
        }
    }
    if (!fuxiOriginalUIKitLayout && objc_getClass("_UIStatusBar")) {
        Class c = objc_getClass("_UIStatusBar");
        Method m = class_getInstanceMethod(c, layout);
        if (m) {
            if (class_addMethod(c, layout, (IMP)fuxiUIKitLayout, method_getTypeEncoding(m))) fuxiOriginalUIKitLayout = (void (*)(id, SEL))method_getImplementation(m);
            else fuxiOriginalUIKitLayout = (void (*)(id, SEL))method_setImplementation(m, (IMP)fuxiUIKitLayout);
        }
    }
    SEL selector = sel_registerName("_visualProviderClass");
    if (!fuxiOriginalSTUIProvider) {
        Method m = class_getInstanceMethod(objc_getClass("STUIStatusBar"), selector);
        if (m && method_getNumberOfArguments(m) == 2) fuxiOriginalSTUIProvider = (Class (*)(id, SEL))method_setImplementation(m, (IMP)fuxiSTUIProvider);
    }
    if (!fuxiOriginalUIKitProvider) {
        Method m = class_getInstanceMethod(objc_getClass("_UIStatusBar"), selector);
        if (m && method_getNumberOfArguments(m) == 2) fuxiOriginalUIKitProvider = (Class (*)(id, SEL))method_setImplementation(m, (IMP)fuxiUIKitProvider);
    }
}
// Probe: a parked thread whose name says whether the hooks are in and which provider the frameworks chose; the kernel's stall
// diagnostics print "fx..." thread names of the watched processes (BootProcessProbe.c).
#include <pthread.h>
#include <objc/message.h>
static void *fuxiStatusBarReport(void *unused) {
    (void)unused;
    for (;;) {
        char name[64];
        snprintf(name, sizeof name, "fx A%d %s g%d h%.0f l%.0f", fuxiAllocSwaps, fuxiLiveProvider, fuxiNudged, fuxiBarH, fuxiLead);
        pthread_setname_np(name);
        sleep(5);
    }
    return NULL;
}
// Round 15+ brightness: V57AP has an always-on display, so CoreBrightness (in backboardd) moves to its AOD/DisplayOff state when
// the screen locks and stops sending brightness-nits after wake. Besides answering NO for AOD support, hook BrightnessSystemInternal
// / BLControl property writes in backboardd to forward slider positions (fuxi-slider) and display power transitions
// (fuxi-display-power) directly to AppleARMBacklight (FuxiBacklight) via IOKit so brightness stays responsive after lock/wake.
static int fuxiAodHooks, fuxiAodAsked, fuxiAodWas = -1, fuxiAodEnAsked, fuxiAodEnWas = -1;
static int fuxiBlPropHooks, fuxiBlCopyHooks, fuxiBlSliders, fuxiBlCopyFixes, fuxiBlOffs, fuxiBlOns;
static double fuxiLastBrightness = 0.5;
static BOOL fuxiHasBrightness = NO;
static BOOL fuxiDisplayOn = YES;
static unsigned fuxiBlService;
static int (*fuxiSetCFProp)(unsigned, void *, void *);
static void fuxiEnsureBacklightService(void) {
    if (fuxiBlService && fuxiSetCFProp) return;
    static void *iokit = NULL;
    if (!iokit) iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    if (!iokit) return;
    if (!fuxiSetCFProp) fuxiSetCFProp = (int (*)(unsigned, void *, void *))dlsym(iokit, "IORegistryEntrySetCFProperty");
    auto matching = (void *(*)(const char *))dlsym(iokit, "IOServiceMatching");
    auto getService = (unsigned (*)(unsigned, void *))dlsym(iokit, "IOServiceGetMatchingService");
    if (!fuxiSetCFProp || !matching || !getService) return;
    unsigned svc = getService(0, matching("AppleARMBacklight"));
    if (svc) fuxiBlService = svc;
}
static void fuxiSendBacklightU32(NSString *key, uint32_t value) {
    fuxiEnsureBacklightService();
    if (!fuxiBlService || !fuxiSetCFProp) return;
    NSNumber *num = [NSNumber numberWithUnsignedInt:value];
    fuxiSetCFProp(fuxiBlService, (__bridge void *)key, (__bridge void *)num);
}
static void fuxiSendBacklightDiag(NSString *msg) {
    static int sent = 0;
    if (!msg || __atomic_fetch_add(&sent, 1, __ATOMIC_RELAXED) >= 72) return;
    fuxiEnsureBacklightService();
    if (!fuxiBlService || !fuxiSetCFProp) return;
    fuxiSetCFProp(fuxiBlService, (__bridge void *)@"fuxi-bl-diag", (__bridge void *)msg);
}
static BOOL fuxiIsBrightnessKey(id keyObj) {
    if (![keyObj isKindOfClass:[NSString class]]) return NO;
    NSString *key = (NSString *)keyObj;
    return [key isEqualToString:@"DisplayBrightness"] || [key isEqualToString:@"DisplayBrightness2"] ||
           [key isEqualToString:@"DisplayBrightnessTarget"] || [key isEqualToString:@"DisplayBrightnessSliderPosition"] ||
           [key isEqualToString:@"Brightness"] || [key isEqualToString:@"DisplayBrightnessAuto"] ||
           [key isEqualToString:@"DisplayNitsKey"] || [key isEqualToString:@"DisplayBrightnessNits"];
}
static NSString *fuxiDescribeVal(id val) {
    if (!val) return @"nil";
    if ([val isKindOfClass:[NSNumber class]]) return [NSString stringWithFormat:@"num(%.3f)", [(NSNumber *)val doubleValue]];
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)val;
        NSMutableString *s = [NSMutableString stringWithString:@"dict{"];
        int n = 0;
        for (id k in d) {
            if (n++ >= 5) { [s appendString:@".."]; break; }
            if (n > 1) [s appendString:@","];
            id v = d[k];
            if ([v isKindOfClass:[NSNumber class]]) [s appendFormat:@"%@=%.3f", k, [(NSNumber *)v doubleValue]];
            else [s appendFormat:@"%@=%s", k, object_getClassName(v)];
        }
        [s appendString:@"}"];
        return s;
    }
    return [NSString stringWithFormat:@"%s", object_getClassName(val)];
}
static id fuxiPatchBrightnessResult(id keyObj, id result, const char *tag) {
    if (!fuxiIsBrightnessKey(keyObj)) return result;
    if (fuxiBlOffs > 0) {
        static int postLogs = 0;
        if (__atomic_fetch_add(&postLogs, 1, __ATOMIC_RELAXED) < 8)
            fuxiSendBacklightDiag([NSString stringWithFormat:@"%s %@=%@ on=%d last=%.3f", tag, keyObj, fuxiDescribeVal(result), (int)fuxiDisplayOn, fuxiLastBrightness]);
    }
    // Always preserve the user's slider position even when DisplayBrightnessFactor drops to 0 during display sleep:
    // hardware OLED blanking goes directly through fuxi-display-power, while letting CBDisplayModuleiOS broadcast
    // Brightness=0.000 at lock leaves Control Center's slider stuck at minimum upon every wake.
    if (!fuxiHasBrightness || fuxiLastBrightness <= 0.005 || !result)
        return result;
    const double nits = 2.0 + 498.0 * fuxiLastBrightness * fuxiLastBrightness * fuxiLastBrightness;
    if ([result isKindOfClass:[NSNumber class]]) {
        if ([(NSNumber *)result doubleValue] < 0.001) {
            ++fuxiBlCopyFixes;
            NSString *k = (NSString *)keyObj;
            if ([k containsString:@"Nits"]) return [NSNumber numberWithDouble:nits];
            return [NSNumber numberWithDouble:fuxiLastBrightness];
        }
    } else if ([result isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)result;
        NSArray *fracKeys = @[@"Brightness", @"DisplayBrightness", @"DisplayBrightnessSliderPosition", @"BrightnessLevel"];
        NSArray *nitsKeys = @[@"NitsPhysical", @"Nits", @"DisplayBrightnessNits"];
        BOOL changed = NO;
        NSMutableDictionary *patched = nil;
        for (NSString *fk in fracKeys) {
            id v = dict[fk];
            if ([v isKindOfClass:[NSNumber class]] && [(NSNumber *)v doubleValue] < 0.001) {
                if (!patched) patched = [dict mutableCopy];
                patched[fk] = [NSNumber numberWithDouble:fuxiLastBrightness];
                changed = YES;
            }
        }
        for (NSString *nk in nitsKeys) {
            id v = dict[nk];
            if ([v isKindOfClass:[NSNumber class]] && [(NSNumber *)v doubleValue] < 0.001) {
                if (!patched) patched = [dict mutableCopy];
                patched[nk] = [NSNumber numberWithDouble:nits];
                changed = YES;
            }
        }
        if (changed) {
            ++fuxiBlCopyFixes;
            return patched;
        }
    }
    return result;
}
static void fuxiObserveBrightnessProp(id keyObj, id propObj) {
    if (![keyObj isKindOfClass:[NSString class]]) return;
    NSString *key = (NSString *)keyObj;
    if ([key isEqualToString:@"DisplayBrightness"] || [key isEqualToString:@"DisplayBrightness2"] ||
        [key isEqualToString:@"DisplayBrightnessTarget"]) {
        double level = -1.0;
        if ([propObj isKindOfClass:[NSNumber class]]) {
            level = [(NSNumber *)propObj doubleValue];
        } else if ([propObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)propObj;
            id b = dict[@"Brightness"] ?: dict[@"DisplayBrightness"];
            if ([b isKindOfClass:[NSNumber class]]) level = [(NSNumber *)b doubleValue];
        }
        if (level >= 0.0 && level <= 1.0) {
            fuxiLastBrightness = level;
            fuxiHasBrightness = YES;
            uint32_t scaled = (uint32_t)(level * 65535.0 + 0.5);
            if (scaled > 65535u) scaled = 65535u;
            ++fuxiBlSliders;
            fuxiSendBacklightU32(@"fuxi-slider", scaled);
        }
    } else if ([key isEqualToString:@"DisplayBrightnessFactor"] || [key isEqualToString:@"DisplayBrightnessFactorWithFade"]) {
        double factor = -1.0;
        if ([propObj isKindOfClass:[NSNumber class]]) {
            factor = [(NSNumber *)propObj doubleValue];
        } else if ([propObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)propObj;
            id f = dict[@"DisplayBrightnessFactor"] ?: dict[@"Factor"];
            if ([f isKindOfClass:[NSNumber class]]) factor = [(NSNumber *)f doubleValue];
        }
        if (factor >= 0.0) {
            const BOOL on = factor > 0.001;
            const BOOL wasOn = fuxiDisplayOn;
            fuxiDisplayOn = on;
            if (on) {
                uint32_t dimScaled = factor >= 0.999 ? 65535u : (uint32_t)(factor * 65535.0 + 0.5);
                if (!wasOn) {
                    ++fuxiBlOns;
                    fuxiSendBacklightDiag([NSString stringWithFormat:@"set %@=%@", key, fuxiDescribeVal(propObj)]);
                    fuxiSendBacklightU32(@"fuxi-display-power", 1u);
                }
                if (dimScaled < 65535u || wasOn) {
                    fuxiSendBacklightU32(@"fuxi-dim-factor", dimScaled);
                }
            } else {
                ++fuxiBlOffs;
                fuxiSendBacklightDiag([NSString stringWithFormat:@"set %@=%@", key, fuxiDescribeVal(propObj)]);
                fuxiSendBacklightU32(@"fuxi-display-power", 0u);
            }
        }
    } else if ([key isEqualToString:@"DisplayMode"] || [key isEqualToString:@"DisplayPower"] || [key isEqualToString:@"DisplayState"]) {
        if ([propObj isKindOfClass:[NSNumber class]]) {
            const long long val = [(NSNumber *)propObj longLongValue];
            const BOOL on = val != 0;
            fuxiDisplayOn = on;
            if (on) ++fuxiBlOns; else ++fuxiBlOffs;
            fuxiSendBacklightDiag([NSString stringWithFormat:@"set %@=%lld", key, val]);
            fuxiSendBacklightU32(@"fuxi-display-power", on ? 1u : 0u);
        }
    } else if ([key hasPrefix:@"Display"] || [key hasPrefix:@"Brightness"] || [key hasPrefix:@"AOD"]) {
        static int miscLogs = 0;
        if (__atomic_fetch_add(&miscLogs, 1, __ATOMIC_RELAXED) < 12)
            fuxiSendBacklightDiag([NSString stringWithFormat:@"set %@=%@", key, fuxiDescribeVal(propObj)]);
    }
}
static void fuxiHookBoolGetter(const char *cls, const char *name, int *asked, int *was) {
    Class c = objc_getClass(cls);
    SEL sel = sel_registerName(name);
    Method m = c ? class_getInstanceMethod(c, sel) : NULL;
    if (!m) return;
    __block BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self) {
        *was = original(self, sel);
        ++*asked;
        return NO;
    }));
    ++fuxiAodHooks;
}
static void fuxiHookNotifyMethods(Class cls, const char *clsName) {
    if (!cls) return;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return;
    NSMutableString *found = [NSMutableString stringWithFormat:@"%s:", clsName];
    int shown = 0;
    for (unsigned int i = 0; i < count; ++i) {
        Method m = list[i];
        SEL sel = method_getName(m);
        const char *name = sel_getName(sel);
        if (!name) continue;
        const BOOL interesting = strstr(name, "notify") || strstr(name, "Notify") || strstr(name, "Notification") ||
                                 strstr(name, "copyProp") || strstr(name, "Factor") || strstr(name, "DisplayMode");
        if (interesting && shown++ < 10) [found appendFormat:@" %s", name];
        const BOOL isNotif = !strncmp(name, "notifyClientsForProperty", 24) ||
                             !strncmp(name, "sendNotification", 16) ||
                             !strncmp(name, "notifyPropertyChanged", 21);
        if (!isNotif) continue;
        const unsigned int nargs = method_getNumberOfArguments(m);
        if (nargs != 4 && nargs != 5) continue;
        char rtype[16] = "", a2[16] = "", a3[16] = "", a4[16] = "";
        method_getReturnType(m, rtype, sizeof rtype);
        method_getArgumentType(m, 2, a2, sizeof a2);
        method_getArgumentType(m, 3, a3, sizeof a3);
        if (nargs == 5) method_getArgumentType(m, 4, a4, sizeof a4);
        if (rtype[0] != 'v' || a2[0] != '@' || a3[0] != '@') continue;
        if (nargs == 4) {
            __block void (*orig)(id, SEL, id, id) = (void (*)(id, SEL, id, id))method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^void(id self, id arg0, id arg1) {
                if (fuxiIsBrightnessKey(arg0)) {
                    orig(self, sel, arg0, fuxiPatchBrightnessResult(arg0, arg1, "notif"));
                } else if (fuxiIsBrightnessKey(arg1)) {
                    orig(self, sel, fuxiPatchBrightnessResult(arg1, arg0, "notif"), arg1);
                } else {
                    orig(self, sel, arg0, arg1);
                }
            }));
        } else {
            if (a4[0] != '@') continue;
            __block void (*orig)(id, SEL, id, id, id) = (void (*)(id, SEL, id, id, id))method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^void(id self, id arg0, id arg1, id arg2) {
                if (fuxiIsBrightnessKey(arg0)) {
                    orig(self, sel, arg0, fuxiPatchBrightnessResult(arg0, arg1, "notif3"), arg2);
                } else if (fuxiIsBrightnessKey(arg1)) {
                    orig(self, sel, fuxiPatchBrightnessResult(arg1, arg0, "notif3"), arg1, arg2);
                } else {
                    orig(self, sel, arg0, arg1, arg2);
                }
            }));
        }
        ++fuxiBlCopyHooks;
        fuxiSendBacklightDiag([NSString stringWithFormat:@"hooked %s.%s", clsName, name]);
    }
    if (shown) fuxiSendBacklightDiag(found);
    free(list);
}
static void fuxiHookBrightnessProps(void) {
    static BOOL hooked;
    if (hooked) return;
    Class bsi = objc_getClass("BrightnessSystemInternal");
    Class blc = objc_getClass("BLControl");
    Class cbd = objc_getClass("CBDisplayModuleiOS");
    if (!bsi && !blc) return;
    if (bsi) {
        SEL s3 = sel_registerName("setProperty:forKey:client:");
        Method m3 = class_getInstanceMethod(bsi, s3);
        if (m3 && method_getNumberOfArguments(m3) == 5) {
            __block BOOL (*orig)(id, SEL, id, id, id) = (BOOL (*)(id, SEL, id, id, id))method_getImplementation(m3);
            method_setImplementation(m3, imp_implementationWithBlock(^BOOL(id self, id prop, id key, id client) {
                fuxiObserveBrightnessProp(key, prop);
                return orig(self, s3, prop, key, client);
            }));
            ++fuxiBlPropHooks;
        }
        SEL s2 = sel_registerName("setProperty:forKey:");
        Method m2 = class_getInstanceMethod(bsi, s2);
        if (m2 && method_getNumberOfArguments(m2) == 4) {
            __block BOOL (*orig)(id, SEL, id, id) = (BOOL (*)(id, SEL, id, id))method_getImplementation(m2);
            method_setImplementation(m2, imp_implementationWithBlock(^BOOL(id self, id prop, id key) {
                fuxiObserveBrightnessProp(key, prop);
                return orig(self, s2, prop, key);
            }));
            ++fuxiBlPropHooks;
        }
        SEL c3 = sel_registerName("copyPropertyForKey:client:");
        Method mc3 = class_getInstanceMethod(bsi, c3);
        if (mc3 && method_getNumberOfArguments(mc3) == 4) {
            __block void *(*orig)(id, SEL, id, id) = (void *(*)(id, SEL, id, id))method_getImplementation(mc3);
            method_setImplementation(mc3, imp_implementationWithBlock(^void *(id self, id key, id client) {
                id obj = (__bridge_transfer id)orig(self, c3, key, client);
                id patched = fuxiPatchBrightnessResult(key, obj, "copy");
                return (__bridge_retained void *)patched;
            }));
            ++fuxiBlCopyHooks;
        }
        SEL c2 = sel_registerName("copyPropertyForKey:");
        Method mc2 = class_getInstanceMethod(bsi, c2);
        if (mc2 && method_getNumberOfArguments(mc2) == 3) {
            __block void *(*orig)(id, SEL, id) = (void *(*)(id, SEL, id))method_getImplementation(mc2);
            method_setImplementation(mc2, imp_implementationWithBlock(^void *(id self, id key) {
                id obj = (__bridge_transfer id)orig(self, c2, key);
                id patched = fuxiPatchBrightnessResult(key, obj, "copy");
                return (__bridge_retained void *)patched;
            }));
            ++fuxiBlCopyHooks;
        }
        fuxiHookNotifyMethods(bsi, "BSI");
    }
    if (blc) {
        if (!fuxiBlPropHooks) {
            SEL sb = sel_registerName("setPropertyWithKey:property:client:");
            Method mb = class_getInstanceMethod(blc, sb);
            if (mb && method_getNumberOfArguments(mb) == 5) {
                __block BOOL (*orig)(id, SEL, id, id, id) = (BOOL (*)(id, SEL, id, id, id))method_getImplementation(mb);
                method_setImplementation(mb, imp_implementationWithBlock(^BOOL(id self, id key, id prop, id client) {
                    fuxiObserveBrightnessProp(key, prop);
                    return orig(self, sb, key, prop, client);
                }));
                ++fuxiBlPropHooks;
            }
        }
        SEL cb = sel_registerName("copyPropertyWithKey:client:");
        Method mcb = class_getInstanceMethod(blc, cb);
        if (mcb && method_getNumberOfArguments(mcb) == 4) {
            __block void *(*orig)(id, SEL, id, id) = (void *(*)(id, SEL, id, id))method_getImplementation(mcb);
            method_setImplementation(mcb, imp_implementationWithBlock(^void *(id self, id key, id client) {
                id obj = (__bridge_transfer id)orig(self, cb, key, client);
                id patched = fuxiPatchBrightnessResult(key, obj, "blc-copy");
                return (__bridge_retained void *)patched;
            }));
            ++fuxiBlCopyHooks;
        }
        fuxiHookNotifyMethods(blc, "BLC");
    }
    if (cbd) fuxiHookNotifyMethods(cbd, "CBD");
    Class cbdisp = objc_getClass("CBDisplayModule");
    if (cbdisp) fuxiHookNotifyMethods(cbdisp, "CBDisp");
    Class cbm = objc_getClass("CBModule");
    if (cbm) fuxiHookNotifyMethods(cbm, "CBM");
    if (fuxiBlPropHooks) hooked = YES;
}
static void fuxiHookAod(void) {
    fuxiHookBrightnessProps();
    static BOOL done;
    if (done || !objc_getClass("CBAODState")) return;
    done = YES;
    fuxiHookBoolGetter("CBAODState", "isAODSupported", &fuxiAodAsked, &fuxiAodWas);
    fuxiHookBoolGetter("CBAODModule", "aodEnabled", &fuxiAodEnAsked, &fuxiAodEnWas);
}
static void *fuxiAodReport(void *unused) {
    (void)unused;
    for (;;) {
        char name[64];
        snprintf(name, sizeof name, "fx bl h%d/%d/%d sl%d f%d p%d/%d",
                 fuxiAodHooks, fuxiBlPropHooks, fuxiBlCopyHooks, fuxiBlSliders, fuxiBlCopyFixes, fuxiBlOffs, fuxiBlOns);
        pthread_setname_np(name);
        sleep(2);
    }
    return NULL;
}
static void (*fuxiOrigMetalLayerSetPF)(id, SEL, NSUInteger);
static void fuxiMetalLayerSetPF(id self, SEL cmd, NSUInteger pf) {
    // Map Apple-proprietary XR10 extended-range formats (BGRA10_XR=552..BGR10_XR_sRGB=555)
    // to RGBA16Float (115), preventing Weather's CAMetalLayerInvalid crash.
    if (pf >= 552 && pf <= 555) pf = 115;
    fuxiOrigMetalLayerSetPF(self, cmd, pf);
}
static void fuxiHookMetalLayer(void) {
    if (fuxiOrigMetalLayerSetPF) return;
    Class cls = objc_getClass("CAMetalLayer");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName("setPixelFormat:"));
    if (m && method_getNumberOfArguments(m) == 3) {
        fuxiOrigMetalLayerSetPF = (void (*)(id, SEL, NSUInteger))method_setImplementation(m, (IMP)fuxiMetalLayerSetPF);
    }
}
__attribute__((constructor)) static void fuxiStatusBarLayout(void) {
    fuxiHookMetalLayer();
    // Round 18: the backboardd hooks (AOD getters, brightness setProperty:forKey:) made backboardd crash at boot (round 17); off.
    if (0 && !strcmp(getprogname(), "backboardd")) {
        fuxiHookAod();
        for (int i = 1; i <= 20; ++i)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)i * 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ fuxiHookAod(); });
        pthread_t thread;
        if (!pthread_create(&thread, NULL, fuxiAodReport, NULL)) pthread_detach(thread);
    }
    if (!strcmp(getprogname(), "SpringBoard") || !strcmp(getprogname(), "Preferences")) {
        pthread_t thread;
        if (!pthread_create(&thread, NULL, fuxiStatusBarReport, NULL)) pthread_detach(thread);
    }
    fuxiHookStatusBars();
    // StatusKitUI may load after this plugin: retry a few times on the main queue (no work inside dyld callbacks).
    for (int i = 1; i <= 5; ++i)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)i * 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ fuxiHookStatusBars(); });
}
'''
    return source


def ensure_os_launchd_plist(unixnu, device, os_profile, dest, keep_dmg, mod, work):
    if dest.is_file():
        return dest
    sys.path.insert(0, str(unixnu / 'scripts'))
    from unixnu.cli import parser as cli_parser
    from unixnu.config import Context
    from unixnu.ipsw import Ipsw

    cli = cli_parser().parse_args(['build', 'kernel', '--os', os_profile, '-D', str(device)])
    ctx = Context(cli)
    os_dmg = Ipsw(ctx).disk_image('OS')
    aea = os_dmg.with_suffix(os_dmg.suffix + '.aea')
    if aea.is_file() and aea.with_suffix(aea.suffix + '.json').is_file():
        aea.unlink()
    try:
        mount_work = work / 'os-launchd-mount'
        mount_work.mkdir(parents=True, exist_ok=True)
        with mod.os_mount(os_dmg, mount_work) as mount:
            src = mount / 'System/Library/xpc/launchd.plist'
            if not src.is_file():
                raise SystemExit(f'Missing System/Library/xpc/launchd.plist in mounted OS image {mount}')
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(src.read_bytes())
    finally:
        if not keep_dmg and os_dmg.is_file():
            os_dmg.unlink()
    return dest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--unixnu', type=Path, required=True, help='Path to the UniXNU checkout')
    parser.add_argument('--apple-trust', type=Path, required=True, help='Original Apple trust cache bundle')
    parser.add_argument('--output-addon', type=Path, required=True, help='Output NGPUADD2 gpuaddon.bin path')
    parser.add_argument('--output-trust', type=Path, required=True, help='Output owner trust bundle path')
    parser.add_argument('--target', choices=('ios27', 'ios', 'macos27'), default='ios27')
    parser.add_argument('--wifi', action='store_true', help='Bundle signed unixnu-wpa_supplicant, WCN7850 firmware, and merged launchd cache')
    parser.add_argument('--os', default='ios-27.0.1-24A446-v57ap', help='OS profile name for launchd.plist extraction when --wifi is set')
    parser.add_argument('--os-launchd-plist', type=Path, default=None, help='Cached original System/Library/xpc/launchd.plist path')
    parser.add_argument('--keep-dmg', action='store_true', help='Keep downloaded OS DMG after extracting launchd.plist')
    args = parser.parse_args()

    device = Path(__file__).resolve().parents[1]
    unixnu = args.unixnu.expanduser().resolve()
    apple_trust = args.apple_trust.expanduser().resolve()
    out_addon = args.output_addon.expanduser().resolve()
    out_trust = args.output_trust.expanduser().resolve()
    if not apple_trust.is_file():
        raise SystemExit(f'Apple trust bundle missing: {apple_trust}')

    # Load UniXNU's build-boot-runtime.py so build_plugin() and addon_hashes() stay identical.
    runtime_script = unixnu / 'scripts/build-boot-runtime.py'
    spec = importlib.util.spec_from_file_location('unixnu_build_boot_runtime', runtime_script)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    out_addon.parent.mkdir(parents=True, exist_ok=True)
    out_trust.parent.mkdir(parents=True, exist_ok=True)

    # Upstream AdrenoMetal@85832c3 has two iPadOS/macOS assumptions that need adaptation for fuxi V57AP:
    # 1. NativeBridgeMetalFrontend.mm:2606 uses MTLBarrierScopeRenderTargets (1<<2, API_UNAVAILABLE(ios));
    #    substitute the equivalent typed bitmask when compiling for iOS.
    # 2. NativeAdrenoMetalPlugin.mm:520-561 hardcodes J820AP (iPadOS 27) QuartzCore addresses relative to
    #    CARenderServerStart (0x1846dce88) and writes directly into __DATA_DIRTY; on V57AP (iPhone 17)
    #    those offsets miss and can corrupt/crash backboardd, while the preceding setenv() calls already
    #    configure CA_DISPLAY_EDR_HEADROOM / CA_FP16_MIN_HEADROOM / CA_ALLOW_EDR_MIRRORING safely.
    frontend = unixnu / 'drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm'
    plugin_mm = unixnu / 'drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm'
    restores = []
    try:
        if args.target in ('ios', 'ios27'):
            if frontend.is_file():
                text = frontend.read_text()
                updated = text
                old = 'if(scope&~(MTLBarrierScopeBuffers|MTLBarrierScopeTextures|MTLBarrierScopeRenderTargets))'
                new = 'if(scope&~(MTLBarrierScopeBuffers|MTLBarrierScopeTextures|(MTLBarrierScope)(1UL<<2)))'
                if old in updated:
                    updated = updated.replace(old, new, 1)
                # Expose -[NBFunctionConstant required] for Weather (com.apple.weather)
                old_fc = (
                    '@property(nonatomic,getter=isRequired) BOOL required;\n'
                    '@end\n'
                    '@implementation NBFunctionConstant\n'
                    '@end'
                )
                new_fc = (
                    '@property(nonatomic) BOOL required;\n'
                    '@end\n'
                    '@implementation NBFunctionConstant\n'
                    '-(BOOL)isRequired {return _required;}\n'
                    '@end'
                )
                if old_fc in updated:
                    updated = updated.replace(old_fc, new_fc, 1)
                # Map XR10 pixel formats (552..555) to RGBA16Float (115) in NBTexture and NBDevice render pipelines
                old_pvrtc = ' if(isPvrtc(out->format)) {'
                new_pvrtc = (
                    ' if(out->format>=552 && out->format<=555)out->format=MTLPixelFormatRGBA16Float;\n'
                    ' if(isPvrtc(out->format)) {'
                )
                if old_pvrtc in updated:
                    updated = updated.replace(old_pvrtc, new_pvrtc, 1)
                old_rp_col = '  p->colors[i]={(uint64_t)a.pixelFormat,(uint64_t)a.writeMask,'
                new_rp_col = (
                    '  uint64_t fuxiPf=(uint64_t)a.pixelFormat;\n'
                    '  if(fuxiPf>=552 && fuxiPf<=555)fuxiPf=MTLPixelFormatRGBA16Float;\n'
                    '  p->colors[i]={fuxiPf,(uint64_t)a.writeMask,'
                )
                if old_rp_col in updated:
                    updated = updated.replace(old_rp_col, new_rp_col, 1)
                if updated != text:
                    restores.append((frontend, text))
                    frontend.write_text(updated)
            if plugin_mm.is_file():
                text = plugin_mm.read_text()
                old_qc = (
                    '#if !TARGET_OS_OSX\n'
                    '        // The stored option values and the framebuffer branch are addresses of iPadOS 27\'s QuartzCore (24A446).'
                )
                new_qc = (
                    '#if !TARGET_OS_OSX\n'
                    '        if (!strcmp(getprogname(), "backboardd") && bootArgSet("fb-bgra=1")) {\n'
                    '            if (void *caStart = dlsym(RTLD_DEFAULT, "CARenderServerStart"))\n'
                    '                gpu->mark(patchFuxiFramebufferBranch(*gpu, caStart));\n'
                    '        }\n'
                    '#endif\n'
                    '#if 0 // Disabled J820AP hardcoded QuartzCore addresses on fuxi V57AP\n'
                    '        // The stored option values and the framebuffer branch are addresses of iPadOS 27\'s QuartzCore (24A446).'
                )
                adapted = adapt_fuxi_plugin(text.replace(old_qc, new_qc, 1))
                restores.append((plugin_mm, text))
                plugin_mm.write_text(adapted)

        plugin = mod.build_plugin(args.target)
    finally:
        for path, original in restores:
            path.write_text(original)
    wifi_report = None
    wifi_cache_report = None
    with tempfile.TemporaryDirectory(prefix='fuxi-gpu-addon-', dir=out_addon.parent) as td:
        work = Path(td)
        candidate_addon = work / 'gpuaddon.bin'
        subprocess.run(
            [sys.executable, str(unixnu / 'scripts/make-gpu-addon.py'), '--publish', '--no-daemon', str(candidate_addon)],
            cwd=unixnu,
            env=dict(os.environ, ADRENO_PLUGIN_DIR=str(plugin)),
            check=True,
        )
        if args.wifi:
            wifi_dir = work / 'wifi'
            subprocess.run(
                [sys.executable, str(device / 'scripts/build-wifi-userspace.py'),
                 str(wifi_dir), args.target, '--unixnu', str(unixnu)],
                cwd=device,
                check=True,
            )
            wifi_report = json.loads((wifi_dir / 'report.json').read_text())
            extra = []
            if wifi_report.get('firmware_prefix'):
                extra += [wifi_report['firmware_prefix'], str(wifi_dir / 'firmware')]
            if args.target != 'macos27':
                plist_path = (args.os_launchd_plist.expanduser().resolve()
                              if args.os_launchd_plist else (work / 'os-launchd.plist'))
                ensure_os_launchd_plist(unixnu, device, args.os, plist_path, args.keep_dmg, mod, work)
                wifi_cache_report = mod.merge_launchd_cache(
                    plist_path, wifi_dir / 'daemons', wifi_dir / 'xpc/launchd.plist',
                )
                wifi_cache_report.update(mod.sign_launchd_cache(wifi_dir / 'xpc/launchd.plist'))
                extra += ['xpc', str(wifi_dir / 'xpc')]
            combined_addon = work / 'gpuaddon-wifi.bin'
            bin_prefix = 'bin' if args.target == 'macos27' else 'wifi-bin'
            subprocess.run(
                [sys.executable, str(unixnu / 'scripts/addon-add-dir.py'),
                 str(candidate_addon), str(combined_addon),
                 bin_prefix, str(wifi_dir / 'bin'),
                 'etc/wifi', str(wifi_dir / 'etc/wifi'),
                 wifi_report.get('daemons_prefix', 'daemons'), str(wifi_dir / 'daemons'),
                 *extra],
                cwd=unixnu,
                check=True,
            )
            candidate_addon = combined_addon
        hashes = mod.addon_hashes(candidate_addon, work / 'addon')
        if not hashes:
            raise SystemExit('No verified executable CDHashes extracted from GPU addon')
        candidate_trust = work / 'owner-trust.bundle'
        subprocess.run(
            [sys.executable, str(unixnu / 'scripts/trust-append-module.py'), str(apple_trust), str(candidate_trust), *hashes],
            cwd=unixnu,
            check=True,
        )
        candidate_addon.replace(out_addon)
        candidate_trust.replace(out_trust)

    report = {
        'target': args.target,
        'plugin_dir': str(plugin),
        'gpu_addon': str(out_addon),
        'gpu_addon_bytes': out_addon.stat().st_size,
        'owner_trust': str(out_trust),
        'cdhashes': hashes,
    }
    if wifi_report is not None:
        report['wifi'] = wifi_report
    if wifi_cache_report is not None:
        report['wifi_launchd_cache'] = wifi_cache_report
    out_addon.with_suffix('.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'PASS: fuxi GPU+WiFi addon ({out_addon.stat().st_size} bytes) + owner trust ({len(hashes)} CDHashes)')


if __name__ == '__main__':
    main()
