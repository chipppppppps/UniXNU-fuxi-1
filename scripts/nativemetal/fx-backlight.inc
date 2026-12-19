// fuxi r401: panel brightness, as our m2v plugin does it (UniXNU-fuxi/scripts/build-fuxi-gpu-addon.py). The ADT has vmm-present, so
// CoreBrightness in backboardd picks VMBLControl, which drops every brightness request: the panel stayed at the boot loader's level.
// initBLControl: takes the physical mode (1 instead of 3). Inactive unless the method has the expected ABI.
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <math.h>
#include <os/log.h>
#include <string.h>
// Round 15+ brightness: V57AP has an always-on display, so CoreBrightness (in backboardd) moves to its AOD/DisplayOff state when
// the screen locks and stops sending brightness-nits after wake. Besides answering NO for AOD support, hook BrightnessSystemInternal
// / BLControl property writes in backboardd to forward slider positions (fuxi-slider) and display power transitions
// (fuxi-display-power) directly to AppleARMBacklight (FuxiBacklight) via IOKit so brightness stays responsive after lock/wake.
static int fuxiAodHooks, fuxiAodAsked, fuxiAodWas = -1, fuxiAodEnAsked, fuxiAodEnWas = -1;
static int fuxiBlPropHooks, fuxiBlCopyHooks, fuxiBlSliders, fuxiBlCopyFixes, fuxiBlOffs, fuxiBlOns;
static double fuxiLastBrightness = 0.5;
static double fuxiLastSentLevel = -1.0;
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
static double fuxiNitsToSliderLevel(double nits) {
    if (nits <= 2.0) return 0.0;
    if (nits >= 500.0) return 1.0;
    return cbrt((nits - 2.0) / 498.0);
}
static double fuxiExtractBrightnessLevel(id keyObj, id val) {
    if (!val) return -1.0;
    NSString *key = [keyObj isKindOfClass:[NSString class]] ? (NSString *)keyObj : nil;
    if ([val isKindOfClass:[NSNumber class]]) {
        double d = [(NSNumber *)val doubleValue];
        if (!isfinite(d) || d < 0.0) return -1.0;
        if (key && [key containsString:@"Nits"]) return fuxiNitsToSliderLevel(d);
        if (d <= 1.0) return d;
        if (d <= 2000.0) return fuxiNitsToSliderLevel(d);
        return -1.0;
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)val;
        id b = dict[@"Brightness"] ?: dict[@"DisplayBrightness"] ?: dict[@"DisplayBrightnessSliderPosition"] ?: dict[@"BrightnessLevel"];
        if ([b isKindOfClass:[NSNumber class]]) {
            double d = [(NSNumber *)b doubleValue];
            if (isfinite(d) && d >= 0.0 && d <= 1.0) return d;
        }
        id n = dict[@"NitsPhysical"] ?: dict[@"Nits"] ?: dict[@"DisplayBrightnessNits"] ?: dict[@"SDRBrightness"];
        if ([n isKindOfClass:[NSNumber class]]) {
            double d = [(NSNumber *)n doubleValue];
            if (isfinite(d) && d > 0.0 && d <= 2000.0) return fuxiNitsToSliderLevel(d);
        }
    }
    return -1.0;
}
static double fuxiExtractSliderFraction(id keyObj, id val) {
    if (!val) return -1.0;
    NSString *key = [keyObj isKindOfClass:[NSString class]] ? (NSString *)keyObj : nil;
    if (key && [key containsString:@"Nits"]) return -1.0;
    if ([val isKindOfClass:[NSNumber class]]) {
        double d = [(NSNumber *)val doubleValue];
        if (isfinite(d) && d >= 0.0 && d <= 1.0) return d;
        return -1.0;
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)val;
        id b = dict[@"Brightness"] ?: dict[@"DisplayBrightness"] ?: dict[@"DisplayBrightnessSliderPosition"] ?: dict[@"BrightnessLevel"];
        if ([b isKindOfClass:[NSNumber class]]) {
            double d = [(NSNumber *)b doubleValue];
            if (isfinite(d) && d >= 0.0 && d <= 1.0) return d;
        }
    }
    return -1.0;
}
static void fuxiForwardAutoBrightness(const char *tag, id keyObj, id val) {
    (void)tag;
    if (!fuxiDisplayOn) return;
    NSString *key = [keyObj isKindOfClass:[NSString class]] ? (NSString *)keyObj : nil;
    if (key && [key isEqualToString:@"DisplayBrightnessAuto"]) return;
    const double level = fuxiExtractSliderFraction(keyObj, val);
    if (level < 0.002 || level > 1.0) return;
    if (fuxiLastSentLevel >= 0.0 && fabs(level - fuxiLastSentLevel) < 0.0015) return;
    fuxiLastBrightness = level;
    fuxiHasBrightness = YES;
    fuxiLastSentLevel = level;
    uint32_t scaled = (uint32_t)(level * 65535.0 + 0.5);
    if (scaled > 65535u) scaled = 65535u;
    ++fuxiBlSliders;
    fuxiSendBacklightU32(@"fuxi-slider", scaled);
}
static void fuxiObserveBrightnessProp(id keyObj, id propObj) {
    if (![keyObj isKindOfClass:[NSString class]]) return;
    NSString *key = (NSString *)keyObj;
    if ([key isEqualToString:@"DisplayBrightness"] || [key isEqualToString:@"DisplayBrightness2"] ||
        [key isEqualToString:@"DisplayBrightnessTarget"]) {
        double level = fuxiExtractBrightnessLevel(keyObj, propObj);
        if (level >= 0.0 && level <= 1.0) {
            fuxiLastBrightness = level;
            fuxiHasBrightness = YES;
            fuxiLastSentLevel = level;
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
                    fuxiForwardAutoBrightness(clsName, arg0, arg1);
                    orig(self, sel, arg0, fuxiPatchBrightnessResult(arg0, arg1, "notif"));
                } else if (fuxiIsBrightnessKey(arg1)) {
                    fuxiForwardAutoBrightness(clsName, arg1, arg0);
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
                    fuxiForwardAutoBrightness(clsName, arg0, arg1);
                    orig(self, sel, arg0, fuxiPatchBrightnessResult(arg0, arg1, "notif3"), arg2);
                } else if (fuxiIsBrightnessKey(arg1)) {
                    fuxiForwardAutoBrightness(clsName, arg1, arg0);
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
    if (cbd) {
        fuxiHookNotifyMethods(cbd, "CBD");
        // Round 597: disable DisplaySyncBrightnessTransactions so CoreBrightness clocks ramps with its
        // built-in 60 Hz dispatch timer instead of CBFrameLink (CADisplayLink), which never ticks on fuxi.
        SEL ssp = sel_registerName("setProperty:forKey:");
        Method msp = class_getInstanceMethod(cbd, ssp);
        if (msp && method_getNumberOfArguments(msp) == 4) {
            __block BOOL (*orig)(id, SEL, id, id) = (BOOL (*)(id, SEL, id, id))method_getImplementation(msp);
            method_setImplementation(msp, imp_implementationWithBlock(^BOOL(id self, id prop, id key) {
                if ([key isKindOfClass:[NSString class]] && [(NSString *)key isEqualToString:@"DisplaySyncBrightnessTransactions"]) {
                    return orig(self, ssp, @NO, key);
                }
                return orig(self, ssp, prop, key);
            }));
            ++fuxiBlCopyHooks;
        }
        SEL sinit = sel_registerName("initWithBacklight:andContext:");
        Method minit = class_getInstanceMethod(cbd, sinit);
        if (minit && method_getNumberOfArguments(minit) == 4) {
            char a2[16] = "", a3[16] = "";
            method_getArgumentType(minit, 2, a2, sizeof a2);
            method_getArgumentType(minit, 3, a3, sizeof a3);
            if ((a2[0] == 'I' || a2[0] == 'i') && a3[0] == '@') {
                __block id (*orig)(id, SEL, unsigned int, id) = (id (*)(id, SEL, unsigned int, id))method_getImplementation(minit);
                method_setImplementation(minit, imp_implementationWithBlock(^id(id self, unsigned int bl, id ctx) {
                    id ret = orig(self, sinit, bl, ctx);
                    if (ret) {
                        BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ret, ssp, @NO, @"DisplaySyncBrightnessTransactions");
                        fuxiSendBacklightDiag([NSString stringWithFormat:@"CBD.init disableSync=%d", (int)ok]);
                    }
                    return ret;
                }));
                ++fuxiBlCopyHooks;
            }
        }
        SEL sstart = sel_registerName("start");
        Method mstart = class_getInstanceMethod(cbd, sstart);
        if (mstart && method_getNumberOfArguments(mstart) == 2) {
            __block void (*orig)(id, SEL) = (void (*)(id, SEL))method_getImplementation(mstart);
            method_setImplementation(mstart, imp_implementationWithBlock(^void(id self) {
                BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(self, ssp, @NO, @"DisplaySyncBrightnessTransactions");
                fuxiSendBacklightDiag([NSString stringWithFormat:@"CBD.start disableSync=%d", (int)ok]);
                orig(self, sstart);
            }));
            ++fuxiBlCopyHooks;
        }
    }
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

static BOOL (*fuxiOriginalInitBLControl)(id, SEL, long long);
static BOOL fuxiInitBLControl(id self, SEL command, long long mode) {
    return fuxiOriginalInitBLControl(self, command, mode == 3 ? 1 : mode);
}
__attribute__((constructor)) static void fuxi_nm_backlight_mode(void) {
    const char *pn = getprogname();
    if (!pn || strcmp(pn, "backboardd")) return;
    @autoreleasepool {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        fuxiHookAod();
        for (int i = 1; i <= 20; ++i)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)i * 250 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ fuxiHookAod(); });
        Method method = class_getInstanceMethod(objc_getClass("BrightnessSystemInternal"), sel_registerName("initBLControl:"));
        char type[16] = "";
        if (method) method_getArgumentType(method, 2, type, sizeof(type));
        if (!method || method_getNumberOfArguments(method) != 3 || !type[0] || !strchr("qQlL", type[0])) {
            os_log_error(OS_LOG_DEFAULT, "fuxi-web backlight: initBLControl: ABI mismatch; inactive");
            return;
        }
        fuxiOriginalInitBLControl = (BOOL (*)(id, SEL, long long))method_setImplementation(method, (IMP)fuxiInitBLControl);
        os_log_error(OS_LOG_DEFAULT, "fuxi-web backlight: physical brightness control selected");
    }
}
