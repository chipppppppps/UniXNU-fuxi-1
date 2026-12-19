// SPDX-License-Identifier: MIT
// Fuxi iOS 27 Apple ID / Activation / Keychain / AMS / Absinthe compatibility dylib.
// Injected into mobileactivationd, akd, accountsd, appleaccountd, appstored, itunesstored,
// amsaccountsd, Preferences, and AppStore via kernel FUXI_P_LCOMPAT (DYLD_INSERT_LIBRARIES).
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>

extern "C" CFTypeRef MGCopyAnswer(CFStringRef key);

enum : unsigned {
    kRoleNone       = 0,
    kRoleActivation = 1u << 0,
    kRoleKeychain   = 1u << 1,
    kRoleBagShim    = 1u << 2,
    kRoleFairPlayUA = 1u << 3,
    kRoleAbsinthe   = 1u << 4,
    kRoleAnisette   = 1u << 5,
    kRoleMescal     = 1u << 6,
    kRoleApsd       = 1u << 7,
    kRoleTorch      = 1u << 8,
};

static unsigned gRoles = kRoleNone;
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static os_log_t gLog = NULL;

static const char *kAbsintheRequestsJson =
    "[{\"criteria\":{\"path\":\"/buyProduct\",\"buyParams\":{\"addFunds\":\"true\"},"
    "\"host\":\"buy.itunes.apple.com\"},\"body\":true},"
    "{\"headers\":[\"X-Apple-I-Client-Time\"],"
    "\"criteria\":{\"regex\":\"^https://.*-?buy[.]itunes[.]apple[.]com.*/offers/device($|[?].*)\"},\"body\":true},"
    "{\"criteria\":{\"regex\":\"^(http|https)://.*-?buy[.]itunes[.]apple[.]com/commerce/adoption/eligibility.*\"},"
    "\"body\":true},"
    "{\"criteria\":{\"regex\":\"^(http|https)://.*-?buy[.]itunes[.]apple[.]com/WebObjects/MZFinance[.]woa/wa"
    "((/com[.]apple[.]jingle[.]app[.]finance[.]DirectAction)?)/adopt.*\"},\"body\":false,"
    "\"params\":[\"udid\",\"serial-no\"]},"
    "{\"criteria\":{\"regex\":\"^(http|https)://play[.]itunes[.]apple[.]com/WebObjects/MZPlay[.]woa/wa/"
    "eligibility/deviceAccountCheck.*\"},\"body\":true},"
    "{\"criteria\":{\"regex\":\"^(http|https)://musicstatus[.]itunes[.]apple[.]com/v1/eligibility/"
    "deviceAccountCheck.*\"},\"body\":true},"
    "{\"criteria\":{\"regex\":\"^(http|https)://mzstorekit(-sb)?[.]itunes[.]apple[.]com/inApps/v1/refund.*\"},"
    "\"body\":false,\"params\":[\"guid\"]},"
    "{\"criteria\":{\"path\":\"/v1/owl/signToken\",\"host\":\"news-client.apple.com\","
    "\"params\":[\"udid\",\"serial-no\"]},\"body\":true},"
    "{\"criteria\":{\"path\":\"/account/reengagement/token/evaluate\"},\"body\":true},"
    "{\"criteria\":{\"path\":\"/adAttribution/reengagement/token/evaluate\"},\"body\":true},"
    "{\"criteria\":{\"regex\":\"^(http|https)://amp-api[.]apps-marketplace[.]apple[.]com/report/2/xp_app_install\"},"
    "\"body\":true}]";

// ============================================================================
// 1. Activation (mobileactivationd)
// ============================================================================
static CFTypeRef fuxi_mg_copy_answer(CFStringRef key) {
    if ((gRoles & kRoleActivation) && key) {
        char name[64];
        if (CFStringGetCString(key, name, sizeof(name), kCFStringEncodingUTF8)) {
            int val = -1;
            if (!strcmp(name, "CertificateProductionStatus") || !strcmp(name, "EffectiveProductionStatusAp")) {
                val = 0;
            } else if (!strcmp(name, "CertificateSecurityMode") || !strcmp(name, "EffectiveSecurityModeSEP")) {
                val = 1;
            }
            if (val >= 0) {
                return CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &val);
            }
        }
    }
    if ((gRoles & kRoleTorch) && key) {
        char name[64];
        if (CFStringGetCString(key, name, sizeof(name), kCFStringEncodingUTF8)) {
            if (!strcmp(name, "FlashlightCapability") ||
                !strcmp(name, "RearFacingCameraFlashCapability") ||
                !strcmp(name, "camera-flash")) {
                return CFRetain(kCFBooleanTrue);
            }
        }
    }
    return MGCopyAnswer(key);
}

static BOOL fuxi_should_hactivate(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

// ============================================================================
// 2. Software Keychain Downgrade (akd, accountsd, appleaccountd, Preferences)
// ============================================================================
static CFDictionaryRef fuxi_downgrade_attrs(CFDictionaryRef attrs) {
    if (!attrs) return NULL;
    if (CFDictionaryGetValue(attrs, kSecAttrAccessControl) != NULL) {
        CFMutableDictionaryRef copy = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, attrs);
        if (!copy) return NULL;
        CFDictionaryRemoveValue(copy, kSecAttrAccessControl);
        CFDictionarySetValue(copy, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);
        return copy;
    }
    CFTypeRef acc = CFDictionaryGetValue(attrs, kSecAttrAccessible);
    if (acc && CFGetTypeID(acc) == CFStringGetTypeID() &&
        CFEqual(acc, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly)) {
        CFMutableDictionaryRef copy = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, attrs);
        if (!copy) return NULL;
        CFDictionarySetValue(copy, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);
        return copy;
    }
    return NULL;
}

static id fuxi_downgrade_dict(id dict) {
    if (![dict isKindOfClass:NSDictionary.class]) return dict;
    CFDictionaryRef fixed = fuxi_downgrade_attrs((__bridge CFDictionaryRef)dict);
    return fixed ? CFBridgingRelease(fixed) : dict;
}

static id fuxi_downgrade_acc(id acc) {
    if ([acc isKindOfClass:NSString.class] &&
        CFEqual((__bridge CFTypeRef)acc, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly)) {
        return (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    }
    return acc;
}

static OSStatus fuxi_sec_item_add(CFDictionaryRef attributes, CFTypeRef *result) {
    if (gRoles & kRoleKeychain) {
        CFDictionaryRef fixed = fuxi_downgrade_attrs(attributes);
        if (fixed) {
            OSStatus st = SecItemAdd(fixed, result);
            CFRelease(fixed);
            return st;
        }
    }
    return SecItemAdd(attributes, result);
}

static OSStatus fuxi_sec_item_update(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    if (gRoles & kRoleKeychain) {
        CFDictionaryRef fixed = fuxi_downgrade_attrs(attributesToUpdate);
        if (fixed) {
            OSStatus st = SecItemUpdate(query, fixed);
            CFRelease(fixed);
            return st;
        }
    }
    return SecItemUpdate(query, attributesToUpdate);
}

__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} gInterpose[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)fuxi_mg_copy_answer, (const void *)MGCopyAnswer},
    {(const void *)fuxi_sec_item_add, (const void *)SecItemAdd},
    {(const void *)fuxi_sec_item_update, (const void *)SecItemUpdate},
};

static IMP gOrigAcdAdd, gOrigAcdUpdate, gOrigAcdMgrAdd, gOrigAcdMgrSet;
static BOOL gHookedAcdAdd, gHookedAcdUpdate, gHookedAcdMgrAdd, gHookedAcdMgrSet;

static void fuxi_acd_add(id self, SEL _cmd, id svc, id user, id grp, id pwd, id opts, NSError **err) {
    auto orig = (void (*)(id, SEL, id, id, id, id, id, NSError **))gOrigAcdAdd;
    orig(self, _cmd, svc, user, grp, pwd, fuxi_downgrade_dict(opts), err);
}

static void fuxi_acd_update(id self, SEL _cmd, id svc, id user, id grp, id vals, id opts, NSError **err) {
    auto orig = (void (*)(id, SEL, id, id, id, id, id, NSError **))gOrigAcdUpdate;
    orig(self, _cmd, svc, user, grp, fuxi_downgrade_dict(vals), fuxi_downgrade_dict(opts), err);
}

static void fuxi_acd_mgr_add(id self, SEL _cmd, id item, id svc, id user, id grp, id acc, BOOL sync, BOOL touchID, NSError **err) {
    (void)touchID;
    auto orig = (void (*)(id, SEL, id, id, id, id, id, BOOL, BOOL, NSError **))gOrigAcdMgrAdd;
    orig(self, _cmd, item, svc, user, grp, fuxi_downgrade_acc(acc), sync, NO, err);
}

static void fuxi_acd_mgr_set(id self, SEL _cmd, id item, id svc, id user, id grp, id acc, BOOL sync, BOOL touchID, id opts, NSError **err) {
    (void)touchID;
    auto orig = (void (*)(id, SEL, id, id, id, id, id, BOOL, BOOL, id, NSError **))gOrigAcdMgrSet;
    orig(self, _cmd, item, svc, user, grp, fuxi_downgrade_acc(acc), sync, NO, fuxi_downgrade_dict(opts), err);
}

// ============================================================================
// 3. AMS Bag Shim (absinthe-requests) + AMSUserAgent FairPlay bypass
// ============================================================================
static IMP gOrigBagArray, gOrigBagValue, gFrozenBagImp;
static Class gBagValueClass, gFailingBagValueClass;
static BOOL gHookedBagArray, gHookedBagValue, gHookedFpUA;

static NSArray *fuxi_absinthe_requests(void) {
    static NSArray *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *d = [NSData dataWithBytesNoCopy:(void *)kAbsintheRequestsJson length:strlen(kAbsintheRequestsJson) freeWhenDone:NO];
        id p = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([p isKindOfClass:NSArray.class]) cached = p;
    });
    return cached;
}

static id fuxi_frozen_bag_value(id key, NSUInteger valueType) {
    if (valueType != 0 || !gBagValueClass || !gFrozenBagImp) return nil;
    NSArray *reqs = fuxi_absinthe_requests();
    if (!reqs) return nil;
    auto fn = (id (*)(id, SEL, id, id, NSUInteger))gFrozenBagImp;
    return fn(gBagValueClass, sel_registerName("frozenBagValueWithKey:value:valueType:"), key, reqs, valueType);
}

static BOOL fuxi_bag_missing(id r) {
    return !r || (gFailingBagValueClass && [r isKindOfClass:gFailingBagValueClass]);
}

static id fuxi_bag_array_for_key(id self, SEL _cmd, id key) {
    auto orig = (id (*)(id, SEL, id))gOrigBagArray;
    id r = orig(self, _cmd, key);
    if ([key isKindOfClass:NSString.class] && [key isEqualToString:@"absinthe-requests"] && fuxi_bag_missing(r)) {
        id frozen = fuxi_frozen_bag_value(key, 0);
        if (frozen) return frozen;
    }
    return r;
}

static id fuxi_bag_value_for_key(id self, SEL _cmd, id key, NSUInteger valueType) {
    auto orig = (id (*)(id, SEL, id, NSUInteger))gOrigBagValue;
    id r = orig(self, _cmd, key, valueType);
    if (valueType == 0 && [key isKindOfClass:NSString.class] && [key isEqualToString:@"absinthe-requests"] && fuxi_bag_missing(r)) {
        id frozen = fuxi_frozen_bag_value(key, valueType);
        if (frozen) return frozen;
    }
    return r;
}

static id fuxi_fp_device_type(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return nil;
}

// ============================================================================
// 4. Unicorn CoreADI Client + AppleAccount Absinthe-free endpoint + UA alignment
// ============================================================================
static IMP gOrigAaSerial, gOrigAaResponseInit, gOrigAaUrlRequest, gOrigAaSigner;
static BOOL gHookedAaSigner, gHookedAaAddAbsinthe, gHookedAaSerial, gHookedAaResponse, gHookedAaUrlRequest;

static NSDictionary *fuxi_fetch_unicorn_anisette(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = { 15, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(6969);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return nil;
    }
    const char *req = "GET /anisette HTTP/1.1\r\nHost: 127.0.0.1:6969\r\nConnection: close\r\n\r\n";
    send(fd, req, strlen(req), 0);
    NSMutableData *resp = [NSMutableData data];
    char buf[1024];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) {
        [resp appendBytes:buf length:(NSUInteger)n];
    }
    close(fd);
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
    if (r.location == NSNotFound) return nil;
    NSData *body = [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
    id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if ([obj isKindOfClass:NSDictionary.class] && [obj[@"ok"] boolValue]) {
        return (NSDictionary *)obj;
    }
    return nil;
}

static NSString *fuxi_iso_utc_now(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    return [df stringFromDate:[NSDate date]];
}

static NSURLRequest *fuxi_aa_url_request(id self, SEL _cmd) {
    auto orig = (NSURLRequest *(*)(id, SEL))gOrigAaUrlRequest;
    NSURLRequest *req = orig(self, _cmd);
    if (!req || !req.URL) return req;
    NSString *urlStr = req.URL.absoluteString ?: @"";
    if ([urlStr containsString:@"icloud.com"] || [urlStr containsString:@"apple.com"]) {
        NSMutableURLRequest *mreq = [req isKindOfClass:NSMutableURLRequest.class]
            ? (NSMutableURLRequest *)req : [req mutableCopy];
        BOOL rewritten = NO;
        // Round 141: Do NOT rewrite /setup/signin/v2/login; test native absd + fairplayd.H2
        NSArray *hdrKeys = [mreq.allHTTPHeaderFields.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSString *bodyKeys = @"";
        if (mreq.HTTPBody.length > 0 && mreq.HTTPBody.length < 8192) {
            id plist = [NSPropertyListSerialization propertyListWithData:mreq.HTTPBody options:0 format:nil error:nil];
            if ([plist isKindOfClass:NSDictionary.class]) {
                NSArray *ks = [[(NSDictionary *)plist allKeys] sortedArrayUsingSelector:@selector(compare:)];
                bodyKeys = [ks componentsJoinedByString:@","];
            }
        }
        os_log(gLog, "FuxiAppleID: AARequest(native) method=%{public}@ bodyLen=%lu bodyKeys=%{public}@ url=%{public}@ hdrs=%{public}@",
               mreq.HTTPMethod ?: @"GET", (unsigned long)mreq.HTTPBody.length, bodyKeys,
               urlStr, [hdrKeys componentsJoinedByString:@","]);
        return mreq;
    }
    return req;
}

static NSData *fuxi_relay_absinthe_sign(NSData *payload) {
    if (!payload) return nil;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = {10, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(16969);
    inet_pton(AF_INET, "192.168.1.25", &addr.sin_addr);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return nil;
    }
    char hdr[256];
    int hl = snprintf(hdr, sizeof(hdr),
                      "POST /absinthe-sign HTTP/1.1\r\nHost: 192.168.1.25:16969\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      (unsigned long)payload.length);
    send(fd, hdr, (size_t)hl, 0);
    if (payload.length > 0) send(fd, payload.bytes, payload.length, 0);
    NSMutableData *resp = [NSMutableData data];
    char buf[2048];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) {
        [resp appendBytes:buf length:(NSUInteger)n];
    }
    close(fd);
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
    if (r.location == NSNotFound) return nil;
    NSData *sig = [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
    return sig.length > 0 ? sig : nil;
}

static void fuxi_aa_signer_sig_for_data(id self, SEL _cmd, NSData *data, void (^completion)(NSData *sig, NSError *err)) {
    (void)self;
    (void)_cmd;
    NSData *copy = [data copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *sig = fuxi_relay_absinthe_sign(copy);
        os_log(gLog, "FuxiAppleID: AAAbsintheSigner RELAY signed %lu bytes -> sigLen=%lu",
               (unsigned long)copy.length, (unsigned long)sig.length);
        if (completion) completion(sig, nil);
    });
}

static void fuxi_req_add_absinthe_header(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    os_log(gLog, "FuxiAppleID: skipped aa_addAbsintheHeader");
}

static id fuxi_aa_serial_number(id self, SEL _cmd) {
    auto orig = (id (*)(id, SEL))gOrigAaSerial;
    id s = orig(self, _cmd);
    if ([s isKindOfClass:NSString.class] && [(NSString *)s length] > 0) return s;
    return @"C02FX24A4460";
}

static id fuxi_aa_response_init(id self, SEL _cmd, NSHTTPURLResponse *httpResp, NSData *data, BOOL isPlist) {
    auto orig = (id (*)(id, SEL, NSHTTPURLResponse *, NSData *, BOOL))gOrigAaResponseInit;
    id r = orig(self, _cmd, httpResp, data, isPlist);
    if (httpResp) {
        NSString *urlStr = httpResp.URL.absoluteString ?: @"(nil)";
        long code = (long)httpResp.statusCode;
        NSString *preview = @"";
        if (data.length > 0 && data.length < 4096) {
            preview = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"<binary>";
            preview = [[preview stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                       stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
            if (preview.length > 480) preview = [preview substringToIndex:480];
        }
        NSString *reason = httpResp.allHeaderFields[@"x-apple-reason-code"]
            ?: httpResp.allHeaderFields[@"X-Apple-Reason-Code"] ?: @"";
        os_log(gLog, "FuxiAppleID: AAResponse status=%ld reason=%{public}@ url=%{public}@ len=%lu body=%{public}@",
               code, reason, urlStr, (unsigned long)data.length, preview);
    }
    return r;
}

// ============================================================================
// System-wide AuthKit Anisette (AKAnisetteProvisioningController + AKAppleIDSession)
// ============================================================================
static IMP gOrigAkAniErr, gOrigAkAniComp, gOrigAkAniReqErr, gOrigAkAniReqComp;
static IMP gOrigAkFetchErr, gOrigAkFetchComp, gOrigAkPrivFetchErr, gOrigAkPrivFetchComp;
static IMP gOrigAkSessGenTask, gOrigAkSessGenReq;
static IMP gOrigNsDataTask, gOrigNsDataTaskComp, gOrigAaDevProvAdd;
static BOOL gHookedAkAniErr, gHookedAkAniComp, gHookedAkAniReqErr, gHookedAkAniReqComp;
static BOOL gHookedAkFetchErr, gHookedAkFetchComp, gHookedAkPrivFetchErr, gHookedAkPrivFetchComp;
static BOOL gHookedAkSessGenTask, gHookedAkSessGenReq;
static BOOL gHookedNsDataTask, gHookedNsDataTaskComp, gHookedAaDevProvAdd;

static NSURLRequest *fuxi_apply_wire_headers(NSURLRequest *req) {
    if (!req || !req.URL) return req;
    NSString *urlStr = req.URL.absoluteString ?: @"";
    BOOL isTarget = [urlStr containsString:@"/setup/signin/v2/login"] ||
                    [urlStr containsString:@"/setup/prefpane/"] ||
                    [urlStr containsString:@"/setup/iosbuddy/"] ||
                    [urlStr containsString:@"/setup/authenticate"] ||
                    [urlStr containsString:@"absinthe"];
    if (!isTarget) return req;
    NSDictionary *hdrs = req.allHTTPHeaderFields ?: @{};
    NSArray *ks = [hdrs.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *sig = hdrs[@"X-Apple-ActionSignature"];
    os_log(gLog, "FuxiAppleID: WireReq(native-abs) method=%{public}@ bodyLen=%lu sigLen=%lu url=%{public}@ hdrs=%{public}@",
           req.HTTPMethod ?: @"GET", (unsigned long)req.HTTPBody.length, (unsigned long)sig.length,
           urlStr, [ks componentsJoinedByString:@","]);
    return req;
}

static NSURLSessionDataTask *fuxi_ns_data_task(id self, SEL _cmd, NSURLRequest *req) {
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *))gOrigNsDataTask)(self, _cmd, patched);
}

static NSURLSessionDataTask *fuxi_ns_data_task_comp(id self, SEL _cmd, NSURLRequest *req,
                                                    void (^completion)(NSData *, NSURLResponse *, NSError *)) {
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))gOrigNsDataTaskComp)(self, _cmd, patched, completion);
}

static void fuxi_aa_dev_prov_add(id self, SEL _cmd, NSMutableURLRequest *req, BOOL sendEmpty) {
    (void)self;
    (void)_cmd;
    (void)sendEmpty;
    NSDictionary *ani = fuxi_fetch_unicorn_anisette();
    if (ani && req) {
        if (ani[@"X-Apple-I-MD"]) [req setValue:ani[@"X-Apple-I-MD"] forHTTPHeaderField:@"X-Apple-I-MD"];
        if (ani[@"X-Apple-I-MD-M"]) [req setValue:ani[@"X-Apple-I-MD-M"] forHTTPHeaderField:@"X-Apple-I-MD-M"];
        if (ani[@"X-Apple-I-MD-RINFO"]) [req setValue:ani[@"X-Apple-I-MD-RINFO"] forHTTPHeaderField:@"X-Apple-I-MD-RINFO"];
        if (ani[@"X-Mme-Device-Id"]) [req setValue:ani[@"X-Mme-Device-Id"] forHTTPHeaderField:@"X-Mme-Device-Id"];
        [req setValue:@"53B61E30966EFBBD6F15539294FF5FA753B61E30966EFBBD6F15539294FF5FA7"
            forHTTPHeaderField:@"X-Apple-I-MD-LU"];
        os_log(gLog, "FuxiAppleID: AADeviceProvisioningSession injected Unicorn ADI");
        return;
    }
    ((void (*)(id, SEL, NSMutableURLRequest *, BOOL))gOrigAaDevProvAdd)(self, _cmd, req, sendEmpty);
}

static id fuxi_make_ak_anisette_data(NSDictionary **outDict) {
    NSDictionary *ani = fuxi_fetch_unicorn_anisette();
    if (outDict) *outDict = ani;
    if (!ani) return nil;
    Class cls = objc_getClass("AKAnisetteData");
    if (!cls) return nil;
    id obj = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
    obj = ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("init"));
    if (!obj) return nil;
    NSString *mid = ani[@"X-Apple-I-MD-M"];
    NSString *otp = ani[@"X-Apple-I-MD"];
    NSString *rinfoStr = ani[@"X-Apple-I-MD-RINFO"] ?: @"17106176";
    unsigned long long rinfo = strtoull(rinfoStr.UTF8String, NULL, 10);
    if (mid) ((void (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName("setMachineID:"), mid);
    if (otp) ((void (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName("setOneTimePassword:"), otp);
    ((void (*)(id, SEL, unsigned long long))objc_msgSend)(obj, sel_registerName("setRoutingInfo:"), rinfo);
    return obj;
}

static id fuxi_ak_ani_err(id self, SEL _cmd, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(sync) -> Unicorn OK");
        return d;
    }
    return ((id (*)(id, SEL, NSError **))gOrigAkAniErr)(self, _cmd, err);
}

static void fuxi_ak_ani_comp(id self, SEL _cmd, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(async) -> Unicorn OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, void (^)(id, NSError *)))gOrigAkAniComp)(self, _cmd, completion);
}

static id fuxi_ak_ani_req_err(id self, SEL _cmd, NSURLRequest *req, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(req-sync) url=%{public}@ -> Unicorn OK", req.URL.absoluteString ?: @"");
        return d;
    }
    return ((id (*)(id, SEL, NSURLRequest *, NSError **))gOrigAkAniReqErr)(self, _cmd, req, err);
}

static void fuxi_ak_ani_req_comp(id self, SEL _cmd, NSURLRequest *req, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(req-async) url=%{public}@ -> Unicorn OK", req.URL.absoluteString ?: @"");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, NSURLRequest *, void (^)(id, NSError *)))gOrigAkAniReqComp)(self, _cmd, req, completion);
}

static id fuxi_ak_fetch_err(id self, SEL _cmd, BOOL prov, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(fetch-sync) -> Unicorn OK");
        return d;
    }
    return ((id (*)(id, SEL, BOOL, NSError **))gOrigAkFetchErr)(self, _cmd, prov, err);
}

static void fuxi_ak_fetch_comp(id self, SEL _cmd, BOOL prov, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(fetch-async) -> Unicorn OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkFetchComp)(self, _cmd, prov, completion);
}

static id fuxi_ak_priv_fetch_err(id self, SEL _cmd, BOOL prov, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(_fetch-sync) -> Unicorn OK");
        return d;
    }
    return ((id (*)(id, SEL, BOOL, NSError **))gOrigAkPrivFetchErr)(self, _cmd, prov, err);
}

static void fuxi_ak_priv_fetch_comp(id self, SEL _cmd, BOOL prov, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(_fetch-async) -> Unicorn OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkPrivFetchComp)(self, _cmd, prov, completion);
}

static NSDictionary *fuxi_patch_ak_headers(NSDictionary *origHdrs, NSURL *url) {
    NSMutableDictionary *m = origHdrs ? [origHdrs mutableCopy] : [NSMutableDictionary dictionary];
    NSDictionary *ani = fuxi_fetch_unicorn_anisette();
    int used = 0;
    if (ani) {
        if (ani[@"X-Apple-I-MD"]) m[@"X-Apple-I-MD"] = ani[@"X-Apple-I-MD"];
        if (ani[@"X-Apple-I-MD-M"]) m[@"X-Apple-I-MD-M"] = ani[@"X-Apple-I-MD-M"];
        if (ani[@"X-Apple-I-MD-RINFO"]) m[@"X-Apple-I-MD-RINFO"] = ani[@"X-Apple-I-MD-RINFO"];
        if (ani[@"X-Mme-Device-Id"]) m[@"X-Mme-Device-Id"] = ani[@"X-Mme-Device-Id"];
        used = 1;
    }
    NSString *urlStr = url.absoluteString ?: @"";
    if ([urlStr containsString:@"/setup/prefpane/"] || [urlStr containsString:@"/setup/signin/"]) {
        m[@"X-MMe-Client-Info"] = @"<MacBookPro13,2> <macOS;13.1;22C65> <com.apple.AuthKit/1 (com.apple.dt.Xcode/3594.4.19)>";
    }
    NSArray *ks = [m.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *md = m[@"X-Apple-I-MD"];
    NSString *mdm = m[@"X-Apple-I-MD-M"];
    os_log(gLog, "FuxiAppleID: AKSessionHeaders adi=%d mdLen=%lu mdmLen=%lu rinfo=%{public}@ url=%{public}@ keys=%{public}@",
           used, (unsigned long)md.length, (unsigned long)mdm.length,
           m[@"X-Apple-I-MD-RINFO"] ?: @"", urlStr, [ks componentsJoinedByString:@","]);
    return m;
}

static void fuxi_ak_sess_gen_task(id self, SEL _cmd, NSURLSessionTask *task, void (^completion)(NSDictionary *, NSError *)) {
    NSURL *url = task.currentRequest.URL ?: task.originalRequest.URL;
    void (^wrapped)(NSDictionary *, NSError *) = ^(NSDictionary *hdrs, NSError *err) {
        NSDictionary *patched = fuxi_patch_ak_headers(hdrs, url);
        if (completion) completion(patched, err);
    };
    ((void (*)(id, SEL, NSURLSessionTask *, void (^)(NSDictionary *, NSError *)))gOrigAkSessGenTask)(self, _cmd, task, wrapped);
}

static NSDictionary *fuxi_ak_sess_gen_req(id self, SEL _cmd, NSURLRequest *req, NSError **err) {
    NSDictionary *hdrs = ((NSDictionary *(*)(id, SEL, NSURLRequest *, NSError **))gOrigAkSessGenReq)(self, _cmd, req, err);
    return fuxi_patch_ak_headers(hdrs, req.URL);
}

static IMP gOrigAkUrlSessHdrs;
static BOOL gHookedAkUrlSessHdrs;

static void fuxi_ak_urlsess_hdrs(id self, SEL _cmd, NSURLSession *sess, NSURLSessionTask *task,
                                 NSURLResponse *resp, void (^completion)(BOOL, NSDictionary *)) {
    NSURL *url = task.currentRequest.URL ?: task.originalRequest.URL;
    void (^wrapped)(BOOL, NSDictionary *) = ^(BOOL ok, NSDictionary *hdrs) {
        NSMutableDictionary *m = hdrs ? [hdrs mutableCopy] : [NSMutableDictionary dictionary];
        NSString *baaErr = m[@"x-apple-baa-error"] ?: m[@"X-Apple-BAA-Error"] ?: @"";
        for (NSString *k in [m.allKeys copy]) {
            NSString *lk = k.lowercaseString;
            if ([lk hasPrefix:@"x-apple-baa"] || [lk isEqualToString:@"x-apple-i-device-type"]) {
                [m removeObjectForKey:k];
            }
        }
        if (!m[@"X-Apple-I-MD-LU"]) {
            m[@"X-Apple-I-MD-LU"] = @"53B61E30966EFBBD6F15539294FF5FA753B61E30966EFBBD6F15539294FF5FA7";
        }
        NSArray *ks = [m.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSString *md = m[@"X-Apple-I-MD"];
        NSString *mdm = m[@"X-Apple-I-MD-M"];
        os_log(gLog, "FuxiAppleID: AKURLSessHdrs(clean) ok=%d strippedBaaErr=%{public}@ mdLen=%lu mdmLen=%lu rinfo=%{public}@ url=%{public}@ keys=%{public}@",
               ok ? 1 : 0, baaErr, (unsigned long)md.length, (unsigned long)mdm.length,
               m[@"X-Apple-I-MD-RINFO"] ?: @"",
               url.absoluteString ?: @"", [ks componentsJoinedByString:@","]);
        if (completion) completion(ok, m);
    };
    ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSURLResponse *, void (^)(BOOL, NSDictionary *)))gOrigAkUrlSessHdrs)(
        self, _cmd, sess, task, resp, wrapped);
}

// ============================================================================
// App Store Mescal / FairPlay SAP signing via on-device Unicorn x86_64 sapd (127.0.0.1:8099)
// ============================================================================
static IMP gOrigMescalPromise, gOrigMescalSessSign, gOrigMescalSessSignBag, gOrigMescalFpInit, gOrigMescalFpComplete, gOrigMescalFpSign;
static BOOL gHookedMescalPromise, gHookedMescalSessSign, gHookedMescalSessSignBag, gHookedMescalFpInit, gHookedMescalFpComplete, gHookedMescalFpSign;
static IMP gOrigPatFetch;
static BOOL gHookedPatFetch;
static IMP gOrigAmsPromiseFinishErr;
static BOOL gHookedAmsPromiseFinishErr;
static IMP gOrigAmsRespDecode;
static BOOL gHookedAmsRespDecode;
static IMP gOrigAmsUrlResultObj;
static BOOL gHookedAmsUrlResultObj;
static IMP gOrigAmsSessDataTask;
static BOOL gHookedAmsSessDataTask;
static IMP gOrigAmsAnisetteHdrs;
static BOOL gHookedAmsAnisetteHdrs;
static IMP gOrigNsSessDataTaskAuth;
static BOOL gHookedNsSessDataTaskAuth;
static IMP gOrigKbSyncAcct, gOrigKbSyncLegacy, gOrigKbSyncSwift;
static BOOL gHookedKbSyncAcct, gHookedKbSyncLegacy, gHookedKbSyncSwift;
static void fuxi_sapd_log(NSString *msg);

static id fuxi_ns_sess_data_task_auth(id self, SEL _cmd, NSURLRequest *req) {
    @try {
        NSURL *u = req.URL;
        if (u && [u.host isEqualToString:@"auth.itunes.apple.com"] && [u.path isEqualToString:@"/auth/v1/native"]) {
            NSURLComponents *comps = [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO];
            if (comps) {
                comps.path = @"/auth/v1/native/fast";
                NSMutableURLRequest *mreq = [req mutableCopy];
                mreq.URL = comps.URL;
                fuxi_sapd_log([NSString stringWithFormat:@"REWRITE[%s] /auth/v1/native -> /auth/v1/native/fast", getprogname() ?: "?"]);
                req = mreq;
            }
        }
    } @catch (NSException *ex) {}
    return ((id (*)(id, SEL, NSURLRequest *))gOrigNsSessDataTaskAuth)(self, _cmd, req);
}

static void fuxi_sapd_log(NSString *msg) {
    if (!msg.length) return;
    NSData *payload = [msg dataUsingEncoding:NSUTF8StringEncoding];
    if (!payload.length) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;
    struct timeval tv = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(8099);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        char hdr[256];
        int hl = snprintf(hdr, sizeof(hdr),
                          "POST /log HTTP/1.1\r\nHost: 127.0.0.1:8099\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                          (unsigned long)payload.length);
        (void)send(fd, hdr, (size_t)hl, 0);
        (void)send(fd, payload.bytes, payload.length, 0);
    }
    close(fd);
}

static NSDictionary *fuxi_fpengine_get_json(NSString *path) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = {15, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(6969);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return nil;
    }
    char req[256];
    int rl = snprintf(req, sizeof(req), "GET %s HTTP/1.1\r\nHost: 127.0.0.1:6969\r\nConnection: close\r\n\r\n", path.UTF8String);
    (void)send(fd, req, (size_t)rl, 0);
    NSMutableData *resp = [NSMutableData data];
    char buf[2048];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) [resp appendBytes:buf length:(size_t)n];
    close(fd);
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange r = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
    if (r.location == NSNotFound) return nil;
    NSData *body = [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
    id parsed = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    return [parsed isKindOfClass:NSDictionary.class] ? (NSDictionary *)parsed : nil;
}

static uint64_t fuxi_extract_dsid(id obj) {
    if (!obj) return 0;
    if ([obj isKindOfClass:NSNumber.class]) return [(NSNumber *)obj unsignedLongLongValue];
    if ([obj isKindOfClass:NSString.class]) return strtoull([(NSString *)obj UTF8String], NULL, 10);
    if ([obj respondsToSelector:sel_registerName("ams_DSID")]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("ams_DSID"));
        return fuxi_extract_dsid(v);
    }
    return 0;
}

static NSDictionary *fuxi_fetch_fpengine_amd(void) {
    NSDictionary *d = fuxi_fpengine_get_json(@"/store");
    if (!d) return nil;
    NSString *otp = d[@"X-Apple-AMD"];
    NSString *mid = d[@"X-Apple-AMD-M"];
    NSString *rinfo = d[@"X-Apple-AMD-RINFO"] ?: @"17106176";
    if (![otp isKindOfClass:NSString.class] || otp.length == 0 ||
        ![mid isKindOfClass:NSString.class] || mid.length == 0) {
        return nil;
    }
    return @{
        @"X-Apple-AMD": otp,
        @"X-Apple-AMD-M": mid,
        @"X-Apple-AMD-RINFO": rinfo,
    };
}

static id fuxi_ams_anisette_ihdrs(id self, SEL _cmd, id req, id account, long type) {
    if (type == 2L) {
        NSDictionary *amd = fuxi_fetch_fpengine_amd();
        if (amd) {
            fuxi_sapd_log([NSString stringWithFormat:@"AMD[%s] type=2 -> fpengine X-Apple-AMD(%lu) X-Apple-AMD-M(%lu) rinfo=%@",
                           getprogname() ?: "?",
                           (unsigned long)[amd[@"X-Apple-AMD"] length],
                           (unsigned long)[amd[@"X-Apple-AMD-M"] length],
                           amd[@"X-Apple-AMD-RINFO"]]);
            return amd;
        }
        fuxi_sapd_log([NSString stringWithFormat:@"AMD[%s] type=2 -> fpengine NIL, fallback", getprogname() ?: "?"]);
    } else if (type == 1L) {
        uint64_t dsid = fuxi_extract_dsid(account);
        if (dsid != 0ULL && dsid != UINT64_MAX && dsid != UINT64_MAX - 1ULL) {
            NSDictionary *d = fuxi_fpengine_get_json([NSString stringWithFormat:@"/md?dsid=%llu", (unsigned long long)dsid]);
            NSString *otp = d[@"X-Apple-MD"];
            NSString *mid = d[@"X-Apple-MD-M"];
            if ([otp isKindOfClass:NSString.class] && otp.length > 0 && [mid isKindOfClass:NSString.class] && mid.length > 0) {
                fuxi_sapd_log([NSString stringWithFormat:@"MD[%s] type=1 dsid=%llu -> X-Apple-MD(%lu)", getprogname() ?: "?", (unsigned long long)dsid, (unsigned long)otp.length]);
                return @{ @"X-Apple-MD": otp, @"X-Apple-MD-M": mid };
            }
            return @{};
        }
    }
    return ((id (*)(id, SEL, id, id, long))gOrigAmsAnisetteHdrs)(self, _cmd, req, account, type);
}

static id fuxi_kb_sync_common(IMP orig, id self, SEL _cmd, id accountID, unsigned int txType, NSError **error) {
    uint64_t dsid = fuxi_extract_dsid(accountID);
    if (dsid != 0ULL) {
        NSDictionary *d = fuxi_fpengine_get_json([NSString stringWithFormat:@"/kbsync?dsid=%llu", (unsigned long long)dsid]);
        NSString *b64 = d[@"kbsync"];
        if ([b64 isKindOfClass:NSString.class] && b64.length > 0) {
            NSData *pkt = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
            if (pkt.length > 0) {
                fuxi_sapd_log([NSString stringWithFormat:@"KBSYNC[%s] dsid=%llu tx=%u -> %luB", getprogname() ?: "?", (unsigned long long)dsid, txType, (unsigned long)pkt.length]);
                if (error) *error = nil;
                return pkt;
            }
        }
    }
    return orig ? ((id (*)(id, SEL, id, unsigned int, NSError **))orig)(self, _cmd, accountID, txType, error) : nil;
}

static id fuxi_kb_sync_acct(id self, SEL _cmd, id accountID, unsigned int txType, NSError **error) {
    return fuxi_kb_sync_common(gOrigKbSyncAcct, self, _cmd, accountID, txType, error);
}
static id fuxi_kb_sync_legacy(id self, SEL _cmd, id accountID, unsigned int txType, NSError **error) {
    return fuxi_kb_sync_common(gOrigKbSyncLegacy, self, _cmd, accountID, txType, error);
}
static id fuxi_kb_sync_swift(id self, SEL _cmd, id accountID, unsigned int txType, NSError **error) {
    return fuxi_kb_sync_common(gOrigKbSyncSwift, self, _cmd, accountID, txType, error);
}

static BOOL fuxi_is_interesting_url(NSString *url) {
    if (!url.length) return NO;
    return [url containsString:@"auth.itunes"] || [url containsString:@"buy.itunes"] ||
           [url containsString:@"-buy.itunes"] || [url containsString:@"authenticate"] ||
           [url containsString:@"buyProduct"];
}

static id fuxi_ams_sess_data_task(id self, SEL _cmd, NSURLRequest *req) {
    @try {
        NSString *url = req.URL.absoluteString ?: @"";
        if (fuxi_is_interesting_url(url)) {
            NSDictionary *hdrs = req.allHTTPHeaderFields ?: @{};
            NSMutableArray *hk = [NSMutableArray array];
            for (NSString *k in hdrs) {
                NSString *v = hdrs[k];
                if ([k.lowercaseString containsString:@"cookie"] || [k.lowercaseString containsString:@"token"]) {
                    [hk addObject:[NSString stringWithFormat:@"%@=<%luB>", k, (unsigned long)v.length]];
                } else {
                    [hk addObject:[NSString stringWithFormat:@"%@=%@", k, v.length > 60 ? [[v substringToIndex:60] stringByAppendingString:@"..."] : v]];
                }
            }
            fuxi_sapd_log([NSString stringWithFormat:@"REQ[%s] %@ %@ body=%luB hdrs={%@}",
                           getprogname() ?: "?", req.HTTPMethod ?: @"?", url,
                           (unsigned long)req.HTTPBody.length, [hk componentsJoinedByString:@"; "]]);
        }
    } @catch (NSException *ex) {}
    return ((id (*)(id, SEL, NSURLRequest *))gOrigAmsSessDataTask)(self, _cmd, req);
}

static void fuxi_dump_url_result(const char *tag, id respObj, NSData *data, id decodedObj, NSError *err) {
    @try {
        NSString *url = [respObj respondsToSelector:@selector(URL)] ? [[respObj URL] absoluteString] : @"";
        if (!fuxi_is_interesting_url(url)) return;
        NSInteger code = [respObj respondsToSelector:@selector(statusCode)] ? [(NSHTTPURLResponse *)respObj statusCode] : 0;
        NSDictionary *rh = [respObj respondsToSelector:@selector(allHeaderFields)] ? [(NSHTTPURLResponse *)respObj allHeaderFields] : @{};
        NSMutableArray *rhl = [NSMutableArray array];
        for (NSString *k in rh) {
            NSString *lk = k.lowercaseString;
            if ([lk hasPrefix:@"x-apple"] || [lk isEqualToString:@"content-type"] || [lk isEqualToString:@"set-cookie"]) {
                NSString *v = [NSString stringWithFormat:@"%@", rh[k]];
                if ([lk isEqualToString:@"set-cookie"]) v = [NSString stringWithFormat:@"<%luB>", (unsigned long)v.length];
                [rhl addObject:[NSString stringWithFormat:@"%@=%@", k, v]];
            }
        }
        NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (!body && data.length > 0) body = [NSString stringWithFormat:@"<bin %luB hex=%@>", (unsigned long)data.length, [[data subdataWithRange:NSMakeRange(0, MIN((NSUInteger)32, data.length))] description]];
        if (body.length > 1500) body = [body substringToIndex:1500];
        fuxi_sapd_log([NSString stringWithFormat:@"RESP[%s/%s] HTTP %ld %@ len=%lu obj=%@ err=%@ rh={%@} body=%@",
                       getprogname() ?: "?", tag, (long)code, url, (unsigned long)data.length,
                       decodedObj ? NSStringFromClass([decodedObj class]) : @"(null)",
                       err ? [NSString stringWithFormat:@"%@(%ld)", err.domain, (long)err.code] : @"nil",
                       [rhl componentsJoinedByString:@"; "], body ?: @""]);
    } @catch (NSException *ex) {}
}

static id fuxi_ams_url_result_obj(id self, SEL _cmd) {
    id obj = ((id (*)(id, SEL))gOrigAmsUrlResultObj)(self, _cmd);
    @try {
        id resp = [self respondsToSelector:@selector(response)] ? [self valueForKey:@"response"] : nil;
        NSData *data = [self respondsToSelector:@selector(data)] ? [self valueForKey:@"data"] : nil;
        fuxi_dump_url_result("URLResult", resp, data, obj, nil);
    } @catch (NSException *ex) {}
    return obj;
}

static id fuxi_ams_resp_decode(id self, SEL _cmd, id result, NSError **err) {
    id out = ((id (*)(id, SEL, id, NSError **))gOrigAmsRespDecode)(self, _cmd, result, err);
    @try {
        id resp = [result respondsToSelector:@selector(response)] ? [result valueForKey:@"response"] : nil;
        NSData *data = [result respondsToSelector:@selector(data)] ? [result valueForKey:@"data"] : nil;
        id obj = [out respondsToSelector:@selector(object)] ? [out valueForKey:@"object"] : out;
        fuxi_dump_url_result("Decoder", resp, data, obj, err ? *err : nil);
    } @catch (NSException *ex) {}
    return out;
}

static void fuxi_con_log(const char *fmt, ...) {
    static int con_fd = -2;
    if (con_fd == -2) {
        con_fd = open("/dev/console", O_WRONLY | O_NOCTTY);
    }
    if (con_fd < 0) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 1, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if (n >= (int)sizeof(buf) - 1) n = (int)sizeof(buf) - 2;
        buf[n++] = '\n';
        (void)write(con_fd, buf, (size_t)n);
    }
}

static BOOL fuxi_ams_promise_finish_err(id self, SEL _cmd, NSError *err) {
    if (err) {
        NSString *dom = err.domain ?: @"?";
        if ([dom containsString:@"AMS"] || [dom containsString:@"AK"] || [dom containsString:@"AppleAccount"] ||
            [dom containsString:@"URL"] || [dom containsString:@"ASD"] || [dom containsString:@"Store"]) {
            if (!([dom isEqualToString:@"AMSErrorDomain"] && (err.code == 7 || err.code == 107))) {
                fuxi_sapd_log([NSString stringWithFormat:@"ERR[%s] %@(%ld) %@ info=%@",
                               getprogname() ?: "?", dom, (long)err.code,
                               err.localizedDescription ?: @"", err.userInfo ?: @{}]);
            }
        }
    }
    return ((BOOL (*)(id, SEL, NSError *))gOrigAmsPromiseFinishErr)(self, _cmd, err);
}

static NSData *fuxi_sapd_sign(NSData *payload) {
    if (!payload) return nil;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = {20, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(8099);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        os_log(gLog, "FuxiMescal: sapd connect(127.0.0.1:8099) failed errno=%d", errno);
        close(fd);
        return nil;
    }
    char hdr[256];
    int hl = snprintf(hdr, sizeof(hdr),
                      "POST /sign HTTP/1.1\r\nHost: 127.0.0.1:8099\r\nContent-Type: application/octet-stream\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      (unsigned long)payload.length);
    send(fd, hdr, (size_t)hl, 0);
    if (payload.length > 0) send(fd, payload.bytes, payload.length, 0);
    NSMutableData *resp = [NSMutableData data];
    char buf[2048];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) {
        [resp appendBytes:buf length:(NSUInteger)n];
    }
    close(fd);
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
    if (r.location == NSNotFound) return nil;
    NSString *statusLine = [[NSString alloc] initWithBytes:resp.bytes length:MIN((NSUInteger)32, r.location) encoding:NSUTF8StringEncoding];
    if (![statusLine containsString:@"200"]) return nil;
    NSData *sig = [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
    return sig.length > 0 ? sig : nil;
}

static id fuxi_mescal_promise(id self, SEL _cmd, id data, NSInteger type, id bag) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    Class promiseCls = objc_getClass("AMSPromise");
    if (sig.length > 0 && promiseCls) {
        id promise = ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), sig);
        os_log(gLog, "FuxiAppleID: AMSMescal signaturePromiseFromData(%lu, type=%ld) -> sapd %lu bytes",
               (unsigned long)[(NSData *)data length], (long)type, (unsigned long)sig.length);
        if (promise) return promise;
    }
    os_log(gLog, "FuxiAppleID: AMSMescal signaturePromiseFromData fallback (sapd nil)");
    return ((id (*)(id, SEL, id, NSInteger, id))gOrigMescalPromise)(self, _cmd, data, type, bag);
}

static id fuxi_mescal_sess_sign(id self, SEL _cmd, id data, id bag, NSError **err) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    if (sig.length > 0) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AMSMescalSession signData(%lu) -> sapd %lu bytes",
               (unsigned long)[(NSData *)data length], (unsigned long)sig.length);
        return sig;
    }
    return ((id (*)(id, SEL, id, id, NSError **))gOrigMescalSessSign)(self, _cmd, data, bag, err);
}

static id fuxi_mescal_fp_init(id self, SEL _cmd, id type, id logKey, NSError **err) {
    NSError *e = nil;
    id res = ((id (*)(id, SEL, id, id, NSError **))gOrigMescalFpInit)(self, _cmd, type, logKey, &e);
    if (res) {
        if (err) *err = e;
        return res;
    }
    if (err) *err = nil;
    os_log(gLog, "FuxiAppleID: AMSMescalFairPlay init failed -> bare signer for sapd");
    return class_createInstance(objc_getClass("AMSMescalFairPlay"), 0);
}

static BOOL fuxi_mescal_fp_complete(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

static id fuxi_mescal_fp_sign(id self, SEL _cmd, id data, NSError **err) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    if (sig.length > 0) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AMSMescalFairPlay signData(%lu) -> sapd %lu bytes",
               (unsigned long)[(NSData *)data length], (unsigned long)sig.length);
        return sig;
    }
    return ((id (*)(id, SEL, id, NSError **))gOrigMescalFpSign)(self, _cmd, data, err);
}

static id fuxi_mescal_sess_sign_bag(id self, SEL _cmd, id data, id bag) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    Class promiseCls = objc_getClass("AMSPromise");
    if (sig.length > 0 && promiseCls) {
        id promise = ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), sig);
        os_log(gLog, "FuxiAppleID: AMSMescalSession signData:bag:(%lu) -> sapd %lu bytes",
               (unsigned long)[(NSData *)data length], (unsigned long)sig.length);
        if (promise) return promise;
    }
    return ((id (*)(id, SEL, id, id))gOrigMescalSessSignBag)(self, _cmd, data, bag);
}

static void fuxi_pat_fetch(id self, SEL _cmd, dispatch_queue_t queue, id handler) {
    if (!handler) {
        ((void (*)(id, SEL, dispatch_queue_t, id))gOrigPatFetch)(self, _cmd, queue, handler);
        return;
    }
    struct {
        void *isa;
        int flags, reserved;
        void *invoke;
        struct {
            unsigned long reserved, size;
            void *rest[3];
        } *descriptor;
    } *b = (__bridge decltype(b))handler;
    const char *sig = (b && (b->flags & (1 << 30))) ? (const char *)b->descriptor->rest[(b->flags & (1 << 25)) ? 2 : 0] : NULL;
    if (!sig || strcmp(sig, "v24@?0@\"NSData\"8@\"NSError\"16") != 0) {
        ((void (*)(id, SEL, dispatch_queue_t, id))gOrigPatFetch)(self, _cmd, queue, handler);
        return;
    }
    void (^done)(NSData *, NSError *) = handler;
    NSError *err = [NSError errorWithDomain:@"NSPErrorDomain" code:1 userInfo:@{
        NSLocalizedDescriptionKey: @"Private Access Tokens are not available on this device"
    }];
    dispatch_async(queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        done(nil, err);
    });
}

// ============================================================================
// Helper + Hook installer
// ============================================================================
static void fuxi_swizzle(Class cls, const char *selName, IMP replacement, IMP *origOut, BOOL *flag, const char *label) {
    if (!cls || *flag) return;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    Class sup = class_getSuperclass(cls);
    if (sup && m == class_getInstanceMethod(sup, sel)) return;
    if (origOut) *origOut = method_getImplementation(m);
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(m));
    *flag = YES;
    os_log(gLog, "FuxiAppleID: hooked %{public}s", label);
}

static BOOL gHookedHactivate;

static void fuxi_install_apsd_hooks(void);
static void fuxi_install_torch_hooks(void);
static void fuxi_install_hooks(void) {
    os_unfair_lock_lock(&gLock);

    if (gRoles & kRoleActivation) {
        Class devType = objc_getClass("DeviceType");
        fuxi_swizzle(devType, "should_hactivate", (IMP)fuxi_should_hactivate, NULL, &gHookedHactivate, "-[DeviceType should_hactivate]");
    }

    if (gRoles & kRoleKeychain) {
        Class acd = objc_getClass("ACDKeychain");
        if (acd) {
            Class meta = object_getClass(acd);
            fuxi_swizzle(meta, "addItemWithServiceName:username:accessGroup:passwordData:options:error:", (IMP)fuxi_acd_add, &gOrigAcdAdd, &gHookedAcdAdd, "+[ACDKeychain addItem]");
            fuxi_swizzle(meta, "updateItemForServiceName:username:accessGroup:newValues:options:error:", (IMP)fuxi_acd_update, &gOrigAcdUpdate, &gHookedAcdUpdate, "+[ACDKeychain updateItem]");
        }
        Class mgr = objc_getClass("ACDKeychainManager");
        if (mgr) {
            Class meta = object_getClass(mgr);
            fuxi_swizzle(meta, "_keychainLock_addItem:forServiceName:username:accessGroup:accessibility:syncable:requiresTouchID:error:", (IMP)fuxi_acd_mgr_add, &gOrigAcdMgrAdd, &gHookedAcdMgrAdd, "+[ACDKeychainManager addItem]");
            fuxi_swizzle(meta, "_keychainLock_setItem:forServiceName:username:accessGroup:accessibility:syncable:requiresTouchID:options:error:", (IMP)fuxi_acd_mgr_set, &gOrigAcdMgrSet, &gHookedAcdMgrSet, "+[ACDKeychainManager setItem]");
        }
    }

    if (gRoles & kRoleBagShim) {
        Class shim = objc_getClass("ISAMSBagShim");
        Class bv = objc_getClass("AMSBagValue");
        Class fbv = objc_getClass("AMSBagFailingDataSource");
        if (bv && !gBagValueClass) {
            Method fm = class_getClassMethod(bv, sel_registerName("frozenBagValueWithKey:value:valueType:"));
            if (fm) {
                gBagValueClass = bv;
                gFrozenBagImp = method_getImplementation(fm);
            }
        }
        if (fbv) gFailingBagValueClass = fbv;
        if (shim) {
            fuxi_swizzle(shim, "arrayForKey:", (IMP)fuxi_bag_array_for_key, &gOrigBagArray, &gHookedBagArray, "-[ISAMSBagShim arrayForKey:]");
            fuxi_swizzle(shim, "bagValueForKey:valueType:", (IMP)fuxi_bag_value_for_key, &gOrigBagValue, &gHookedBagValue, "-[ISAMSBagShim bagValueForKey:valueType:]");
        }
    }

    if (gRoles & kRoleFairPlayUA) {
        Class ua = objc_getClass("AMSUserAgent");
        fuxi_swizzle(ua, "_iOSComponentFairPlayDeviceType", (IMP)fuxi_fp_device_type, NULL, &gHookedFpUA, "-[AMSUserAgent _iOSComponentFairPlayDeviceType]");
    }

    if (gRoles & kRoleAbsinthe) {
        Class signer = objc_getClass("AAAbsintheSigner");
        fuxi_swizzle(signer, "signatureForData:completion:", (IMP)fuxi_aa_signer_sig_for_data, &gOrigAaSigner, &gHookedAaSigner, "-[AAAbsintheSigner signatureForData:completion:]");
        Class devInfo = objc_getClass("AADeviceInfo");
        fuxi_swizzle(devInfo, "serialNumber", (IMP)fuxi_aa_serial_number, &gOrigAaSerial, &gHookedAaSerial, "-[AADeviceInfo serialNumber]");
        Class aaResp = objc_getClass("AAResponse");
        fuxi_swizzle(aaResp, "initWithHTTPResponse:data:bodyIsPlist:", (IMP)fuxi_aa_response_init, &gOrigAaResponseInit, &gHookedAaResponse, "-[AAResponse initWithHTTPResponse:data:bodyIsPlist:]");
        Class aaReq = objc_getClass("AARequest");
        fuxi_swizzle(aaReq, "urlRequest", (IMP)fuxi_aa_url_request, &gOrigAaUrlRequest, &gHookedAaUrlRequest, "-[AARequest urlRequest]");
        Class nsSess = objc_getClass("NSURLSession");
        fuxi_swizzle(nsSess, "dataTaskWithRequest:", (IMP)fuxi_ns_data_task, &gOrigNsDataTask, &gHookedNsDataTask, "-[NSURLSession dataTaskWithRequest:]");
        fuxi_swizzle(nsSess, "dataTaskWithRequest:completionHandler:", (IMP)fuxi_ns_data_task_comp, &gOrigNsDataTaskComp, &gHookedNsDataTaskComp, "-[NSURLSession dataTaskWithRequest:completionHandler:]");
    }

    if (gRoles & kRoleAnisette) {
        Class akSess = objc_getClass("AKAppleIDSession");
        fuxi_swizzle(akSess, "URLSession:task:getAppleIDHeadersForResponse:completionHandler:", (IMP)fuxi_ak_urlsess_hdrs, &gOrigAkUrlSessHdrs, &gHookedAkUrlSessHdrs, "-[AKAppleIDSession URLSession:task:getAppleIDHeadersForResponse:completionHandler:]");
    }

    if (gRoles & kRoleApsd) {
        fuxi_install_apsd_hooks();
    }
    if (gRoles & kRoleTorch) {
        fuxi_install_torch_hooks();
    }
    if (gRoles & kRoleMescal) {
        Class mescal = objc_getClass("AMSMescal");
        if (mescal) {
            Class meta = object_getClass(mescal);
            fuxi_swizzle(meta, "signaturePromiseFromData:type:bag:", (IMP)fuxi_mescal_promise, &gOrigMescalPromise, &gHookedMescalPromise, "+[AMSMescal signaturePromiseFromData:type:bag:]");
        }
        Class msess = objc_getClass("AMSMescalSession");
        fuxi_swizzle(msess, "signData:bag:error:", (IMP)fuxi_mescal_sess_sign, &gOrigMescalSessSign, &gHookedMescalSessSign, "-[AMSMescalSession signData:bag:error:]");
        fuxi_swizzle(msess, "signData:bag:", (IMP)fuxi_mescal_sess_sign_bag, &gOrigMescalSessSignBag, &gHookedMescalSessSignBag, "-[AMSMescalSession signData:bag:]");
        Class mfp = objc_getClass("AMSMescalFairPlay");
        fuxi_swizzle(mfp, "initWithMescalType:logKey:error:", (IMP)fuxi_mescal_fp_init, &gOrigMescalFpInit, &gHookedMescalFpInit, "-[AMSMescalFairPlay initWithMescalType:logKey:error:]");
        fuxi_swizzle(mfp, "isComplete", (IMP)fuxi_mescal_fp_complete, &gOrigMescalFpComplete, &gHookedMescalFpComplete, "-[AMSMescalFairPlay isComplete]");
        fuxi_swizzle(mfp, "signData:error:", (IMP)fuxi_mescal_fp_sign, &gOrigMescalFpSign, &gHookedMescalFpSign, "-[AMSMescalFairPlay signData:error:]");
        Class pat = objc_getClass("NSPPrivateAccessTokenFetcher");
        fuxi_swizzle(pat, "fetchTokenWithQueue:completionHandler:", (IMP)fuxi_pat_fetch, &gOrigPatFetch, &gHookedPatFetch, "-[NSPPrivateAccessTokenFetcher fetchTokenWithQueue:completionHandler:]");
        Class mp = objc_getClass("AMSMutablePromise");
        fuxi_swizzle(mp, "finishWithError:", (IMP)fuxi_ams_promise_finish_err, &gOrigAmsPromiseFinishErr, &gHookedAmsPromiseFinishErr, "-[AMSMutablePromise finishWithError:]");
        Class dec = objc_getClass("AMSURLResponseDecoder");
        fuxi_swizzle(dec, "resultFromResult:error:", (IMP)fuxi_ams_resp_decode, &gOrigAmsRespDecode, &gHookedAmsRespDecode, "-[AMSURLResponseDecoder resultFromResult:error:]");
        Class ures = objc_getClass("AMSURLResult");
        fuxi_swizzle(ures, "object", (IMP)fuxi_ams_url_result_obj, &gOrigAmsUrlResultObj, &gHookedAmsUrlResultObj, "-[AMSURLResult object]");
        Class usess = objc_getClass("AMSURLSession");
        fuxi_swizzle(usess, "dataTaskPromiseWithRequest:", (IMP)fuxi_ams_sess_data_task, &gOrigAmsSessDataTask, &gHookedAmsSessDataTask, "-[AMSURLSession dataTaskPromiseWithRequest:]");
        Class amsAni = objc_getClass("AMSAnisette");
        if (amsAni) {
            Class meta = object_getClass(amsAni);
            fuxi_swizzle(meta, "_headersForRequest:account:type:", (IMP)fuxi_ams_anisette_ihdrs, &gOrigAmsAnisetteHdrs, &gHookedAmsAnisetteHdrs, "+[AMSAnisette _headersForRequest:account:type:]");
        }
        Class amsKb = objc_getClass("AMSKeybag");
        if (amsKb) {
            fuxi_swizzle(amsKb, "keybagSyncDataWithAccountID:transactionType:error:", (IMP)fuxi_kb_sync_acct, &gOrigKbSyncAcct, &gHookedKbSyncAcct, "-[AMSKeybag keybagSyncDataWithAccountID:transactionType:error:]");
            fuxi_swizzle(amsKb, "keybagSyncData:transactionType:outError:", (IMP)fuxi_kb_sync_legacy, &gOrigKbSyncLegacy, &gHookedKbSyncLegacy, "-[AMSKeybag keybagSyncData:transactionType:outError:]");
            fuxi_swizzle(amsKb, "keybagSyncDataWithAccountID:transactionType:errorForSwift:", (IMP)fuxi_kb_sync_swift, &gOrigKbSyncSwift, &gHookedKbSyncSwift, "-[AMSKeybag keybagSyncDataWithAccountID:transactionType:errorForSwift:]");
        }
        const char *prog = getprogname();
        if (prog && !strcmp(prog, "accountsd")) {
            Class nsSess = objc_getClass("NSURLSession");
            fuxi_swizzle(nsSess, "dataTaskWithRequest:", (IMP)fuxi_ns_sess_data_task_auth, &gOrigNsSessDataTaskAuth, &gHookedNsSessDataTaskAuth, "-[NSURLSession dataTaskWithRequest:] (auth_native->fast)");
        }
    }

    os_unfair_lock_unlock(&gLock);
}

static void fuxi_install_akd_aps_hook(void);

static void fuxi_image_added(const struct mach_header *mh, intptr_t slide) {
    (void)mh;
    (void)slide;
    fuxi_install_hooks();
    const char *p = getprogname();
    if (p && !strcmp(p, "akd")) fuxi_install_akd_aps_hook();
}

static id (*orig_aps_publicToken)(id, SEL) = nullptr;
static id fuxi_aps_publicToken(id self, SEL _cmd) {
    id tok = orig_aps_publicToken ? orig_aps_publicToken(self, _cmd) : nil;
    if (tok) return tok;
    static const uint8_t kFallbackApsToken[32] = {
        0x46, 0x55, 0x58, 0x49, 0x41, 0x50, 0x53, 0x54,
        0x4f, 0x4b, 0x45, 0x4e, 0x32, 0x34, 0x41, 0x34,
        0x34, 0x36, 0x56, 0x35, 0x37, 0x41, 0x50, 0x01,
        0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09
    };
    return [NSData dataWithBytes:kFallbackApsToken length:sizeof(kFallbackApsToken)];
}

static void fuxi_install_akd_aps_hook(void) {
    static bool done = false;
    if (done) return;
    Class cls = objc_getClass("APSConnection");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName("publicToken"));
    if (!m) return;
    orig_aps_publicToken = (id (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)fuxi_aps_publicToken);
    done = true;
    os_log(gLog, "FuxiAppleID: hooked -[APSConnection publicToken] in akd (bypass 118s APSTokenPopulate stall)");
}

static SecIdentityRef gApsdIdentity = NULL;
static BOOL gApsdTriedLoad = NO;
static BOOL (*gOrigApsBaaEnabled)(id, SEL);
static BOOL (*gOrigApsUseMulti)(id, SEL);
static BOOL (*gOrigApsDevIdSup)(id, SEL);
static BOOL (*gOrigApsAlbertSup)(id, SEL);
static void (*gOrigApsCopyId)(id, SEL, SecIdentityRef *);
static BOOL (*gOrigApsHasChanged)(id, SEL);
static BOOL gHookedApsBaa, gHookedApsMulti, gHookedApsDevId, gHookedApsAlbert, gHookedApsCopy, gHookedApsChanged;

static SecIdentityRef fuxi_apsd_copy_identity(void) {
    os_unfair_lock_lock(&gLock);
    if (gApsdIdentity) {
        SecIdentityRef out = (SecIdentityRef)CFRetain(gApsdIdentity);
        os_unfair_lock_unlock(&gLock);
        return out;
    }
    if (!gApsdTriedLoad) {
        gApsdTriedLoad = YES;
        static const char *const kP12Paths[] = {
            "/usr/lib/apns_identity.p12",
            "/private/var/ngpu/fp-engines/apns_identity.p12",
            "/private/var/hakios_sapd/apns_identity.p12",
            "/private/var/mobile/Library/ApplePushService/apns_identity.p12",
        };
        static const char *const kPassPaths[] = {
            "/usr/lib/apns_identity.pass",
            "/private/var/ngpu/fp-engines/apns_identity.pass",
            "/private/var/hakios_sapd/apns_identity.pass",
            "/private/var/mobile/Library/ApplePushService/apns_identity.pass",
        };
        for (size_t i = 0; i < sizeof(kP12Paths) / sizeof(kP12Paths[0]) && !gApsdIdentity; ++i) {
            NSData *p12 = [NSData dataWithContentsOfFile:@(kP12Paths[i])];
            if (!p12 || p12.length < 128) continue;
            NSString *pass = [NSString stringWithContentsOfFile:@(kPassPaths[i]) encoding:NSUTF8StringEncoding error:nil];
            pass = pass ? [pass stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]] : @"";
            CFArrayRef items = NULL;
            NSDictionary *opts = @{ (__bridge id)kSecImportExportPassphrase : pass };
            OSStatus st = SecPKCS12Import((__bridge CFDataRef)p12, (__bridge CFDictionaryRef)opts, &items);
            if (st == errSecSuccess && items) {
                for (CFIndex j = 0; j < CFArrayGetCount(items); ++j) {
                    CFTypeRef elem = CFArrayGetValueAtIndex(items, j);
                    if (!elem || CFGetTypeID(elem) != CFDictionaryGetTypeID()) continue;
                    CFTypeRef val = CFDictionaryGetValue((CFDictionaryRef)elem, kSecImportItemIdentity);
                    if (val && CFGetTypeID(val) == SecIdentityGetTypeID()) {
                        gApsdIdentity = (SecIdentityRef)CFRetain(val);
                        os_log_error(gLog, "FuxiAppleID[apsd]: loaded standalone P12 identity from %{public}s (%lu bytes)", kP12Paths[i], (unsigned long)p12.length);
                        break;
                    }
                }
                CFRelease(items);
            } else {
                os_log_error(gLog, "FuxiAppleID[apsd]: SecPKCS12Import failed path=%{public}s st=%d", kP12Paths[i], (int)st);
            }
        }
    }
    SecIdentityRef out = gApsdIdentity ? (SecIdentityRef)CFRetain(gApsdIdentity) : NULL;
    os_unfair_lock_unlock(&gLock);
    return out;
}
static BOOL fuxi_apsd_has_id(void) {
    SecIdentityRef idRef = fuxi_apsd_copy_identity();
    if (idRef) { CFRelease(idRef); return YES; }
    return NO;
}
static BOOL fuxi_aps_baa_enabled(id self, SEL _cmd) { return fuxi_apsd_has_id() ? NO : (gOrigApsBaaEnabled ? gOrigApsBaaEnabled(self, _cmd) : NO); }
static BOOL fuxi_aps_use_multi(id self, SEL _cmd) { return fuxi_apsd_has_id() ? NO : (gOrigApsUseMulti ? gOrigApsUseMulti(self, _cmd) : NO); }
static BOOL fuxi_aps_dev_id_sup(id self, SEL _cmd) { return fuxi_apsd_has_id() ? NO : (gOrigApsDevIdSup ? gOrigApsDevIdSup(self, _cmd) : NO); }
static BOOL fuxi_aps_albert_sup(id self, SEL _cmd) { return fuxi_apsd_has_id() ? YES : (gOrigApsAlbertSup ? gOrigApsAlbertSup(self, _cmd) : NO); }
static void fuxi_aps_copy_id(id self, SEL _cmd, SecIdentityRef *outId) {
    SecIdentityRef idRef = fuxi_apsd_copy_identity();
    if (idRef) {
        if (outId) *outId = idRef; else CFRelease(idRef);
        return;
    }
    if (gOrigApsCopyId) gOrigApsCopyId(self, _cmd, outId);
}
static BOOL fuxi_aps_has_changed(id self, SEL _cmd) { return fuxi_apsd_has_id() ? NO : (gOrigApsHasChanged ? gOrigApsHasChanged(self, _cmd) : NO); }

static void fuxi_install_apsd_hooks(void) {
    static BOOL loggedInit = NO;
    if (!loggedInit) {
        loggedInit = YES;
        SecIdentityRef testId = fuxi_apsd_copy_identity();
        os_log_error(gLog, "FuxiAppleID[apsd]: init identity=%{public}s", testId ? "LOADED" : "NULL");
        if (testId) CFRelease(testId);
    }
    Class util = objc_getClass("APSIdentityUtilities");
    if (util) {
        Class utilMeta = object_getClass(util);
        fuxi_swizzle(util, "baaPushIdentityEnabled", (IMP)fuxi_aps_baa_enabled, (IMP *)&gOrigApsBaaEnabled, &gHookedApsBaa, "APSIdentityUtilities.baa");
        if (!gHookedApsBaa && utilMeta) fuxi_swizzle(utilMeta, "baaPushIdentityEnabled", (IMP)fuxi_aps_baa_enabled, (IMP *)&gOrigApsBaaEnabled, &gHookedApsBaa, "+APSIdentityUtilities.baa");
        fuxi_swizzle(util, "useMultiIdentityProvider", (IMP)fuxi_aps_use_multi, (IMP *)&gOrigApsUseMulti, &gHookedApsMulti, "APSIdentityUtilities.multi");
        if (!gHookedApsMulti && utilMeta) fuxi_swizzle(utilMeta, "useMultiIdentityProvider", (IMP)fuxi_aps_use_multi, (IMP *)&gOrigApsUseMulti, &gHookedApsMulti, "+APSIdentityUtilities.multi");
        fuxi_swizzle(util, "deviceIdentitySupported", (IMP)fuxi_aps_dev_id_sup, (IMP *)&gOrigApsDevIdSup, &gHookedApsDevId, "APSIdentityUtilities.devid");
        if (!gHookedApsDevId && utilMeta) fuxi_swizzle(utilMeta, "deviceIdentitySupported", (IMP)fuxi_aps_dev_id_sup, (IMP *)&gOrigApsDevIdSup, &gHookedApsDevId, "+APSIdentityUtilities.devid");
        fuxi_swizzle(util, "albertIdentitySupported", (IMP)fuxi_aps_albert_sup, (IMP *)&gOrigApsAlbertSup, &gHookedApsAlbert, "APSIdentityUtilities.albert");
        if (!gHookedApsAlbert && utilMeta) fuxi_swizzle(utilMeta, "albertIdentitySupported", (IMP)fuxi_aps_albert_sup, (IMP *)&gOrigApsAlbertSup, &gHookedApsAlbert, "+APSIdentityUtilities.albert");
    }
    Class kc = objc_getClass("APSKeychainClientIdentityProvider");
    if (kc) {
        fuxi_swizzle(kc, "_copyClientIdentityFromKeychain:", (IMP)fuxi_aps_copy_id, (IMP *)&gOrigApsCopyId, &gHookedApsCopy, "APSKeychain.copyId");
        fuxi_swizzle(kc, "hasUnderlyingIdentityChanged", (IMP)fuxi_aps_has_changed, (IMP *)&gOrigApsHasChanged, &gHookedApsChanged, "APSKeychain.changed");
    }
}

#include <sys/sysctl.h>
#include <mach/mach.h>

static float gFuxiTorchLevel = 0.0f;
static bool gHookedAvfHas = false, gHookedAvfInit = false, gHookedAvfAvail = false, gHookedAvfOver = false;
static bool gHookedAvfLevel = false, gHookedAvfOn = false, gHookedAvfOff = false, gHookedAvfSet = false;
static bool gHookedAvfBeam = false, gHookedSbHas = false, gHookedSbAvail = false, gHookedSbOver = false;
static bool gHookedSbSetLevel = false, gHookedSbOn = false, gHookedSbOff = false, gHookedSbPrivOn = false, gHookedSbPrivOff = false;
static IMP gOrigAvfDummy = NULL;
static void (*gOrigSbSetLevel)(id, SEL, NSUInteger) = NULL;
static void (*gOrigSbOn)(id, SEL, id) = NULL;
static void (*gOrigSbOff)(id, SEL, id) = NULL;
static void (*gOrigSbPrivOn)(id, SEL) = NULL;
static void (*gOrigSbPrivOff)(id, SEL) = NULL;
static void fuxi_torch_write_sysctl(float level);

static void fuxi_sb_privOn(id self, SEL _cmd) {
    if (gOrigSbPrivOn) gOrigSbPrivOn(self, _cmd);
    if (gFuxiTorchLevel <= 0.0f) gFuxiTorchLevel = 0.5f;
    fuxi_torch_write_sysctl(gFuxiTorchLevel);
}

static void fuxi_sb_privOff(id self, SEL _cmd) {
    if (gOrigSbPrivOff) gOrigSbPrivOff(self, _cmd);
    gFuxiTorchLevel = 0.0f;
    fuxi_torch_write_sysctl(0.0f);
}

static void fuxi_sb_setLevel(id self, SEL _cmd, NSUInteger level) {
    if (gOrigSbSetLevel) gOrigSbSetLevel(self, _cmd, level);
    float f = (level == 0) ? 0.0f : ((level >= 4) ? 1.0f : (float)level * 0.25f);
    fuxi_torch_write_sysctl(f);
}

static void fuxi_sb_turnOn(id self, SEL _cmd, id reason) {
    if (gOrigSbOn) gOrigSbOn(self, _cmd, reason);
    if (gFuxiTorchLevel <= 0.0f) {
        gFuxiTorchLevel = 0.5f;
        fuxi_torch_write_sysctl(0.5f);
    }
}

static void fuxi_sb_turnOff(id self, SEL _cmd, id reason) {
    if (gOrigSbOff) gOrigSbOff(self, _cmd, reason);
    gFuxiTorchLevel = 0.0f;
    fuxi_torch_write_sysctl(0.0f);
}

static id fuxi_avf_init(id self, SEL _cmd) {
    (void)_cmd;
    // Bypass AVFlashlight's real -init (which calls _setupFlashlight and returns nil without a camera).
    return self;
}

static BOOL fuxi_avf_beamWidthSupported(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static uint32_t gTorchConn = 0;

static void fuxi_torch_write_sysctl(float level) {
    if (level < 0.0f) level = 0.0f;
    if (level > 1.0f) level = 1.0f;
    int pct = (int)(level * 100.0f + 0.5f);
    if (level > 0.0f && pct == 0) pct = 1;
    // Try IOKit ShengAudioService selector 9 first (works inside SpringBoard sandbox)
    static void *iokit = NULL;
    typedef CFMutableDictionaryRef (*fn_match)(const char *);
    typedef uint32_t (*fn_get)(uint32_t, CFDictionaryRef);
    typedef int (*fn_open)(uint32_t, uint32_t, uint32_t, uint32_t *);
    typedef int (*fn_call)(uint32_t, uint32_t, const uint64_t *, uint32_t, uint64_t *, uint32_t *);
    typedef int (*fn_rel)(uint32_t);
    static fn_match pMatch = NULL;
    static fn_get pGet = NULL;
    static fn_open pOpen = NULL;
    static fn_call pCall = NULL;
    static fn_rel pRel = NULL;
    if (!iokit) {
        iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (iokit) {
            pMatch = (fn_match)dlsym(iokit, "IOServiceMatching");
            pGet = (fn_get)dlsym(iokit, "IOServiceGetMatchingService");
            pOpen = (fn_open)dlsym(iokit, "IOServiceOpen");
            pCall = (fn_call)dlsym(iokit, "IOConnectCallScalarMethod");
            pRel = (fn_rel)dlsym(iokit, "IOObjectRelease");
        }
    }
    static int gLastSentPct = -1;
    if (pct == gLastSentPct) return;
    if (!gTorchConn && pMatch && pGet && pOpen) {
        uint32_t svc = pGet(0, pMatch("ShengAudio"));
        if (svc) {
            pOpen(svc, mach_task_self(), 0, &gTorchConn);
            if (pRel) pRel(svc);
        }
    }
    if (gTorchConn && pCall) {
        uint64_t arg = (uint64_t)pct;
        int kr = pCall(gTorchConn, 9, &arg, 1, NULL, NULL);
        if (kr == 0) {
            gLastSentPct = pct;
            return;
        }
    }
    (void)sysctlbyname("kern.fuxi_torch", NULL, NULL, &pct, sizeof(pct));
}

static BOOL fuxi_avf_hasFlashlight(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static BOOL fuxi_avf_isAvailable(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static BOOL fuxi_avf_isOverheated(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static float fuxi_avf_flashlightLevel(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return gFuxiTorchLevel;
}

static BOOL fuxi_avf_turnPowerOn(id self, SEL _cmd, NSError **outError) {
    (void)_cmd;
    if (outError) *outError = nil;
    if (gFuxiTorchLevel <= 0.0f) {
        [self willChangeValueForKey:@"flashlightLevel"];
        gFuxiTorchLevel = 0.5f;
        fuxi_torch_write_sysctl(gFuxiTorchLevel);
        [self didChangeValueForKey:@"flashlightLevel"];
    }
    return YES;
}

static void fuxi_avf_turnPowerOff(id self, SEL _cmd) {
    (void)_cmd;
    [self willChangeValueForKey:@"flashlightLevel"];
    gFuxiTorchLevel = 0.0f;
    fuxi_torch_write_sysctl(0.0f);
    [self didChangeValueForKey:@"flashlightLevel"];
}

static BOOL fuxi_avf_setFlashlightLevel(id self, SEL _cmd, float level, NSError **outError) {
    (void)_cmd;
    if (outError) *outError = nil;
    if (level < 0.0f) level = 0.0f;
    if (level > 1.0f) level = 1.0f;
    [self willChangeValueForKey:@"flashlightLevel"];
    gFuxiTorchLevel = level;
    fuxi_torch_write_sysctl(level);
    [self didChangeValueForKey:@"flashlightLevel"];
    return YES;
}

static void fuxi_install_torch_hooks(void) {
    Class avf = objc_getClass("AVFlashlight");
    if (avf) {
        Class avfMeta = object_getClass((id)avf);
        if (avfMeta) fuxi_swizzle(avfMeta, "hasFlashlight", (IMP)fuxi_avf_hasFlashlight, &gOrigAvfDummy, &gHookedAvfHas, "+AVFlashlight.hasFlashlight");
        fuxi_swizzle(avf, "init", (IMP)fuxi_avf_init, &gOrigAvfDummy, &gHookedAvfInit, "AVFlashlight.init");
        fuxi_swizzle(avf, "isAvailable", (IMP)fuxi_avf_isAvailable, &gOrigAvfDummy, &gHookedAvfAvail, "AVFlashlight.isAvailable");
        fuxi_swizzle(avf, "isOverheated", (IMP)fuxi_avf_isOverheated, &gOrigAvfDummy, &gHookedAvfOver, "AVFlashlight.isOverheated");
        fuxi_swizzle(avf, "flashlightLevel", (IMP)fuxi_avf_flashlightLevel, &gOrigAvfDummy, &gHookedAvfLevel, "AVFlashlight.flashlightLevel");
        fuxi_swizzle(avf, "turnPowerOnWithError:", (IMP)fuxi_avf_turnPowerOn, &gOrigAvfDummy, &gHookedAvfOn, "AVFlashlight.turnPowerOn");
        fuxi_swizzle(avf, "turnPowerOff", (IMP)fuxi_avf_turnPowerOff, &gOrigAvfDummy, &gHookedAvfOff, "AVFlashlight.turnPowerOff");
        fuxi_swizzle(avf, "setFlashlightLevel:withError:", (IMP)fuxi_avf_setFlashlightLevel, &gOrigAvfDummy, &gHookedAvfSet, "AVFlashlight.setFlashlightLevel");
        fuxi_swizzle(avf, "beamWidthControlSupported", (IMP)fuxi_avf_beamWidthSupported, &gOrigAvfDummy, &gHookedAvfBeam, "AVFlashlight.beamWidth");
    }
    Class sb = objc_getClass("SBUIFlashlightController");
    if (sb) {
        Class sbMeta = object_getClass((id)sb);
        if (sbMeta) fuxi_swizzle(sbMeta, "deviceSupportsFlashlight", (IMP)fuxi_avf_hasFlashlight, &gOrigAvfDummy, &gHookedSbHas, "+SBUIFlashlightController.supports");
        fuxi_swizzle(sb, "isAvailable", (IMP)fuxi_avf_isAvailable, &gOrigAvfDummy, &gHookedSbAvail, "SBUIFlashlightController.isAvailable");
        fuxi_swizzle(sb, "isOverheated", (IMP)fuxi_avf_isOverheated, &gOrigAvfDummy, &gHookedSbOver, "SBUIFlashlightController.isOverheated");
        fuxi_swizzle(sb, "setLevel:", (IMP)fuxi_sb_setLevel, (IMP *)&gOrigSbSetLevel, &gHookedSbSetLevel, "SBUIFlashlightController.setLevel");
        fuxi_swizzle(sb, "turnFlashlightOnForReason:", (IMP)fuxi_sb_turnOn, (IMP *)&gOrigSbOn, &gHookedSbOn, "SBUIFlashlightController.turnOn");
        fuxi_swizzle(sb, "turnFlashlightOffForReason:", (IMP)fuxi_sb_turnOff, (IMP *)&gOrigSbOff, &gHookedSbOff, "SBUIFlashlightController.turnOff");
        fuxi_swizzle(sb, "_turnPowerOn", (IMP)fuxi_sb_privOn, (IMP *)&gOrigSbPrivOn, &gHookedSbPrivOn, "SBUIFlashlightController._turnPowerOn");
        fuxi_swizzle(sb, "_turnPowerOff", (IMP)fuxi_sb_privOff, (IMP *)&gOrigSbPrivOff, &gHookedSbPrivOff, "SBUIFlashlightController._turnPowerOff");
    }
}

__attribute__((constructor)) static void fuxi_appleid_init(void) {
    const char *prog = getprogname();
    gLog = os_log_create("org.unixnu.fuxi.appleid", "compat");
    if (!prog) return;
    if (!strcmp(prog, "mobileactivationd")) {
        gRoles = kRoleActivation;
    } else if (!strcmp(prog, "akd")) {
        gRoles = kRoleKeychain | kRoleAnisette;
        fuxi_install_akd_aps_hook();
    } else if (!strcmp(prog, "accountsd") || !strcmp(prog, "appstored") ||
               !strcmp(prog, "itunesstored") || !strcmp(prog, "amsaccountsd") ||
               !strcmp(prog, "AppStore")) {
        void *h = dlopen("/usr/lib/libRedwoodStore.dylib", RTLD_NOW);
        os_log(gLog, "FuxiAppleID: %{public}s dlopen(libRedwoodStore.dylib) -> %p err=%{public}s", prog, h, h ? "ok" : (dlerror() ?: "?"));
        if (h) return;
        gRoles = kRoleKeychain | kRoleBagShim | kRoleFairPlayUA | kRoleAnisette | kRoleMescal;
    } else if (!strcmp(prog, "appleaccountd")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleAnisette;
    } else if (!strcmp(prog, "Preferences")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleFairPlayUA | kRoleAnisette | kRoleMescal;
    } else if (!strcmp(prog, "Weather") || !strcmp(prog, "weatherd") || !strcmp(prog, "WeatherWidget") ||
               !strcmp(prog, "Stocks") || !strcmp(prog, "StocksWidget")) {
        gRoles = kRoleMescal;
    } else if (!strcmp(prog, "apsd")) {
        gRoles = kRoleApsd;
        fuxi_install_apsd_hooks();
    } else if (!strcmp(prog, "SpringBoard")) {
        gRoles = kRoleTorch;
        fuxi_install_torch_hooks();
    }
    if (gRoles != kRoleNone) {
        os_log(gLog, "FuxiAppleID: loaded in %{public}s roles=0x%x", prog, gRoles);
        fuxi_install_hooks();
        _dyld_register_func_for_add_image(fuxi_image_added);
    }
}
