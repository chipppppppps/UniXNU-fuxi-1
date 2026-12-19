// fuxi r406: auto-brightness with a virtual light sensor. CBABModuleiOS looks the light service's registry ID up in the IORegistry and
// creates its controller (AABC) only when an entry exists; the service of fuxi-sensord is virtual and has none, so iOS said "no light sensor"
// and hid the switch. The entry is only searched for optional tuning properties. While the module takes the service, its ID is the one of
// the backlight driver. Inactive unless the service object has the expected layout.
// the IOKit headers clash with the plug-in's own definitions: look the five functions up
static BOOL (*fuxiOriginalAddAls)(id, SEL, void *);
static BOOL fuxiAddAls(id self, SEL command, void *service) {
    static CFNumberRef (*registryID)(void *);
    static Boolean (*conforms)(void *, uint32_t, uint32_t);
    static CFMutableDictionaryRef (*idMatching)(uint64_t), (*nameMatching)(const char *);
    static uint32_t (*lookup)(uint32_t, CFDictionaryRef);
    static int (*entryID)(uint32_t, uint64_t *), (*drop)(uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        registryID = (CFNumberRef (*)(void *))dlsym(RTLD_DEFAULT, "IOHIDServiceClientGetRegistryID");
        conforms = (Boolean (*)(void *, uint32_t, uint32_t))dlsym(RTLD_DEFAULT, "IOHIDServiceClientConformsTo");
        idMatching = (CFMutableDictionaryRef (*)(uint64_t))dlsym(RTLD_DEFAULT, "IORegistryEntryIDMatching");
        nameMatching = (CFMutableDictionaryRef (*)(const char *))dlsym(RTLD_DEFAULT, "IOServiceMatching");
        lookup = (uint32_t (*)(uint32_t, CFDictionaryRef))dlsym(RTLD_DEFAULT, "IOServiceGetMatchingService");
        entryID = (int (*)(uint32_t, uint64_t *))dlsym(RTLD_DEFAULT, "IORegistryEntryGetRegistryEntryID");
        drop = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, "IOObjectRelease");
    });
    if (!service || !registryID || !conforms || !idMatching || !nameMatching || !lookup || !entryID || !drop || !conforms(service, 0xff00, 4)) return fuxiOriginalAddAls(self, command, service);
    CFNumberRef *slot = (CFNumberRef *)((uint8_t *)service + 0x10), own = registryID(service);
    uint64_t value = 0, entry = 0;
    if (own && *slot == own) CFNumberGetValue(own, kCFNumberSInt64Type, &value);
    uint32_t real = value ? lookup(0, idMatching(value)) : 0;
    uint32_t panel = real ? 0 : lookup(0, nameMatching("AppleARMBacklight"));
    if (panel) entryID(panel, &entry);
    os_log_error(OS_LOG_DEFAULT, "fuxi-web als: service id %llx, registry entry %d, stand-in %llx", value, real != 0, entry);
    if (real) drop(real);
    if (panel) drop(panel);
    if (!value || !entry) return fuxiOriginalAddAls(self, command, service);
    CFNumberRef other = CFNumberCreate(NULL, kCFNumberSInt64Type, &entry);
    *slot = other;
    const BOOL result = fuxiOriginalAddAls(self, command, service);
    *slot = own;
    CFRelease(other);
    return result;
}
__attribute__((constructor)) static void fuxi_nm_als(void) {
    const char *pn = getprogname();
    if (!pn || strcmp(pn, "backboardd")) return;
    @autoreleasepool {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        Method method = class_getInstanceMethod(objc_getClass("CBABModuleiOS"), sel_registerName("addHIDServiceClient:"));
        char type[32] = "";
        if (method) method_getArgumentType(method, 2, type, sizeof(type));
        if (!method || method_getNumberOfArguments(method) != 3 || type[0] != '^') {
            os_log_error(OS_LOG_DEFAULT, "fuxi-web als: ABI mismatch (%{public}s); inactive", type);
            return;
        }
        fuxiOriginalAddAls = (BOOL (*)(id, SEL, void *))method_setImplementation(method, (IMP)fuxiAddAls);
    }
}
