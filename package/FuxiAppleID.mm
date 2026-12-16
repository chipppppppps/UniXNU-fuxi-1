// SPDX-License-Identifier: MIT
// Fuxi iOS 27 Apple ID / Activation / Keychain / AMS / Absinthe compatibility dylib.
// Injected into mobileactivationd, akd, accountsd, appleaccountd, appstored, itunesstored,
// amsaccountsd, Preferences, and AppStore via kernel FUXI_P_LCOMPAT (DYLD_INSERT_LIBRARIES).
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern "C" CFTypeRef MGCopyAnswer(CFStringRef key);

enum : unsigned {
    kRoleNone       = 0,
    kRoleActivation = 1u << 0,
    kRoleKeychain   = 1u << 1,
    kRoleBagShim    = 1u << 2,
    kRoleFairPlayUA = 1u << 3,
    kRoleAbsinthe   = 1u << 4,
    kRoleAnisette     = 1u << 5,
    kRoleMescal       = 1u << 6,
    kRoleStoreCatalog = 1u << 7,
    kRoleInstalld     = 1u << 8,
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
// 4. Redwood Anisette Client (127.0.0.1:6969) + AppleAccount / Absinthe Hooks
// ============================================================================
static IMP gOrigAaSerial, gOrigAaResponseInit, gOrigAaUrlRequest, gOrigAaSigner;
static BOOL gHookedAaSigner, gHookedAaAddAbsinthe, gHookedAaSerial, gHookedAaResponse, gHookedAaUrlRequest;

static NSDictionary *fuxi_fetch_anisette(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = { 20, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(6969);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int err = errno;
        close(fd);
        os_log_error(gLog, "FuxiAppleID: anisetted connect(127.0.0.1:6969) failed errno=%d", err);
        return nil;
    }
    const char *req = "GET / HTTP/1.1\r\nHost: 127.0.0.1:6969\r\nConnection: close\r\n\r\n";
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
    if (r.location == NSNotFound) {
        os_log_error(gLog, "FuxiAppleID: anisetted / malformed resp len=%lu", (unsigned long)resp.length);
        return nil;
    }
    NSData *body = [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
    id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *d = (NSDictionary *)obj;
        NSString *md = d[@"X-Apple-I-MD"];
        NSString *mdm = d[@"X-Apple-I-MD-M"];
        if ([md isKindOfClass:NSString.class] && md.length > 0 &&
            [mdm isKindOfClass:NSString.class] && mdm.length > 0) {
            return d;
        }
    }
    NSString *bodyPreview = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] ?: @"<binary>";
    if (bodyPreview.length > 160) bodyPreview = [bodyPreview substringToIndex:160];
    os_log_error(gLog, "FuxiAppleID: anisetted / not-ok body=%{public}@", bodyPreview);
    return nil;
}

static BOOL fuxi_trigger_anisette_reprovision(const char *reason) {
    static int64_t sLastMs = 0;
    struct timespec ts;
    int64_t nowMs = (clock_gettime(CLOCK_MONOTONIC, &ts) == 0)
        ? ((int64_t)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL) : 0LL;
    if (nowMs > 0 && sLastMs > 0 && (nowMs - sLastMs) < 15000LL) {
        return fuxi_fetch_anisette() != nil;
    }
    sLastMs = nowMs;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct timeval tv = { 20, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(6969);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }
    const char *req = "GET /reprovision HTTP/1.1\r\nHost: 127.0.0.1:6969\r\nConnection: close\r\n\r\n";
    send(fd, req, strlen(req), 0);
    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    close(fd);
    BOOL ok = NO;
    if (n > 0) {
        buf[n] = '\0';
        ok = (strstr(buf, "200 OK") != NULL);
    }
    os_log_error(gLog, "FuxiAppleID: /reprovision(%{public}s) -> ok=%d", reason ?: "?", ok ? 1 : 0);
    return ok;
}

static NSString *fuxi_iso_utc_now(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    return [df stringFromDate:[NSDate date]];
}

static BOOL fuxi_proc_wants_icloud_align(void) {
    const char *p = getprogname();
    if (!p) return NO;
    return !strcmp(p, "akd") || !strcmp(p, "accountsd") ||
           !strcmp(p, "appleaccountd") || !strcmp(p, "Preferences") ||
           !strcmp(p, "ind") || !strcmp(p, "familycircled") || !strcmp(p, "cloudd");
}

static BOOL fuxi_host_is_icloud(NSString *host) {
    if (!host || host.length == 0) return NO;
    NSString *lh = host.lowercaseString;
    return [lh isEqualToString:@"icloud.com"] || [lh hasSuffix:@".icloud.com"];
}

static BOOL fuxi_host_is_gsa(NSString *host, NSString *urlStr) {
    NSString *lh = (host ?: @"").lowercaseString;
    if ([lh isEqualToString:@"gsa.apple.com"] || [lh hasSuffix:@".gsa.apple.com"] ||
        [lh isEqualToString:@"gsas.apple.com"] || [lh hasSuffix:@".gsas.apple.com"] ||
        [lh isEqualToString:@"idmsa.apple.com"] || [lh hasSuffix:@".idmsa.apple.com"]) {
        return YES;
    }
    return [urlStr containsString:@"/grandslam/GsService2"];
}

static void fuxi_align_icloud_mreq(NSMutableURLRequest *mreq);

static NSURLRequest *fuxi_aa_url_request(id self, SEL _cmd) {
    auto orig = (NSURLRequest *(*)(id, SEL))gOrigAaUrlRequest;
    NSURLRequest *req = orig(self, _cmd);
    if (!req || !req.URL) return req;
    NSString *urlStr = req.URL.absoluteString ?: @"";
    NSString *host = req.URL.host ?: @"";
    if (fuxi_host_is_icloud(host) || [urlStr containsString:@"apple.com"]) {
        NSMutableURLRequest *mreq = [req isKindOfClass:NSMutableURLRequest.class]
            ? (NSMutableURLRequest *)req : [req mutableCopy];
        if (fuxi_proc_wants_icloud_align() && fuxi_host_is_icloud(host)) {
            fuxi_align_icloud_mreq(mreq);
        }
        NSArray *hdrKeys = [mreq.allHTTPHeaderFields.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSString *bodyKeys = @"";
        if (mreq.HTTPBody.length > 0 && mreq.HTTPBody.length < 8192) {
            id plist = [NSPropertyListSerialization propertyListWithData:mreq.HTTPBody options:0 format:nil error:nil];
            if ([plist isKindOfClass:NSDictionary.class]) {
                NSArray *ks = [[(NSDictionary *)plist allKeys] sortedArrayUsingSelector:@selector(compare:)];
                bodyKeys = [ks componentsJoinedByString:@","];
            }
        }
        os_log_error(gLog, "FuxiAppleID: AARequest(aligned) method=%{public}@ bodyLen=%lu bodyKeys=%{public}@ url=%{public}@ hdrs=%{public}@",
               mreq.HTTPMethod ?: @"GET", (unsigned long)mreq.HTTPBody.length, bodyKeys,
               urlStr, [hdrKeys componentsJoinedByString:@","]);
        return mreq;
    }
    return req;
}

static void fuxi_load_absinthe_relay(char *hostOut, size_t hostCap, uint16_t *portOut) {
    strlcpy(hostOut, "192.168.1.25", hostCap);
    *portOut = 16969;
    static const char *const kPaths[] = {
        "/private/var/db/fuxi-absinthe-relay.txt",
        "/private/var/ngpu/etc/absinthe-relay.txt",
    };
    for (size_t i = 0; i < sizeof(kPaths) / sizeof(kPaths[0]); ++i) {
        FILE *f = fopen(kPaths[i], "r");
        if (!f) continue;
        char line[128] = {0};
        const char *got = fgets(line, sizeof(line), f);
        fclose(f);
        if (!got) continue;
        line[strcspn(line, "\r\n \t#")] = 0;
        if (!line[0]) continue;
        uint16_t port = 16969;
        char *colon = strchr(line, ':');
        if (colon) {
            *colon = 0;
            unsigned long p = strtoul(colon + 1, NULL, 10);
            if (p > 0 && p <= 65535) port = (uint16_t)p;
        }
        if (!line[0]) continue;
        strlcpy(hostOut, line, hostCap);
        *portOut = port;
        return;
    }
}

static int fuxi_connect_timeout(const char *host, uint16_t port, int timeout_ms, int *errOut) {
    if (errOut) *errOut = 0;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (errOut) *errOut = errno;
        return -1;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct sockaddr_in addr = {};
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        if (errOut) *errOut = EINVAL;
        close(fd);
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        if (errOut) *errOut = errno;
        close(fd);
        return -1;
    }
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc != 0) {
        if (errno != EINPROGRESS) {
            if (errOut) *errOut = errno;
            close(fd);
            return -1;
        }
        struct pollfd pfd = { fd, POLLOUT, 0 };
        int pr;
        do {
            pr = poll(&pfd, 1, timeout_ms);
        } while (pr < 0 && errno == EINTR);
        int so_err = 0;
        socklen_t so_len = sizeof(so_err);
        if (pr <= 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0 || so_err != 0) {
            if (errOut) *errOut = (pr == 0) ? ETIMEDOUT : (so_err ? so_err : errno);
            close(fd);
            return -1;
        }
    }
    fcntl(fd, F_SETFL, flags);
    return fd;
}

static NSData *fuxi_http_request_raw(const char *host, uint16_t port, const char *method,
                                     const char *reqPath, NSData *payload,
                                     int connTimeoutMs, int ioTimeoutSec, int *statusOut, int *errOut) {
    if (statusOut) *statusOut = 0;
    if (errOut) *errOut = 0;
    int err = 0;
    int fd = -1;
    if (host && strcmp(host, "127.0.0.1") == 0) {
        fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            if (errOut) *errOut = errno;
            return nil;
        }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        struct timeval tv = {ioTimeoutSec > 0 ? ioTimeoutSec : 15, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        struct sockaddr_in addr = {};
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_port = htons(port);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            if (errOut) *errOut = errno;
            close(fd);
            return nil;
        }
    } else {
        fd = fuxi_connect_timeout(host, port, connTimeoutMs, &err);
        if (fd < 0 && err == ETIMEDOUT && connTimeoutMs >= 2500) {
            fd = fuxi_connect_timeout(host, port, connTimeoutMs, &err);
        }
        if (fd < 0) {
            if (errOut) *errOut = err;
            return nil;
        }
        struct timeval tv = {ioTimeoutSec, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    }
    char hdr[256];
    int hl = snprintf(hdr, sizeof(hdr),
                      "%s %s HTTP/1.1\r\nHost: %s:%u\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      method, reqPath, host, (unsigned)port, (unsigned long)payload.length);
    NSMutableData *wire = [NSMutableData dataWithCapacity:(NSUInteger)hl + payload.length];
    [wire appendBytes:hdr length:(NSUInteger)hl];
    if (payload.length > 0) [wire appendData:payload];
    const uint8_t *wp = (const uint8_t *)wire.bytes;
    size_t wrem = wire.length;
    while (wrem > 0) {
        ssize_t wn = send(fd, wp, wrem, 0);
        if (wn < 0 && errno == EINTR) continue;
        if (wn <= 0) {
            if (errOut) *errOut = (wn < 0) ? errno : EPIPE;
            close(fd);
            return nil;
        }
        wp += (size_t)wn;
        wrem -= (size_t)wn;
    }
    NSMutableData *resp = [NSMutableData data];
    char buf[2048];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) {
        [resp appendBytes:buf length:(NSUInteger)n];
    }
    if (n < 0 && resp.length == 0 && errOut) *errOut = errno;
    close(fd);
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
    if (r.location == NSNotFound) {
        if (errOut && *errOut == 0) *errOut = EPROTO;
        return nil;
    }
    NSString *hdrStr = [[NSString alloc] initWithBytes:resp.bytes length:r.location encoding:NSUTF8StringEncoding] ?: @"";
    int code = 0;
    if (hdrStr.length >= 12) {
        const char *sp = strchr(hdrStr.UTF8String, ' ');
        if (sp) code = atoi(sp + 1);
    }
    if (statusOut) *statusOut = code;
    if (code != 200) return nil;
    return [resp subdataWithRange:NSMakeRange(NSMaxRange(r), resp.length - NSMaxRange(r))];
}

static BOOL fuxi_absinthe_relay_reachable(void) {
    static int64_t sLastCheckMs = 0;
    static BOOL sLastOk = NO;
    struct timespec ts;
    int64_t nowMs = (clock_gettime(CLOCK_MONOTONIC, &ts) == 0)
        ? ((int64_t)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL) : 0LL;
    int64_t ttlMs = sLastOk ? 30000LL : 2000LL;
    if (nowMs > 0 && sLastCheckMs > 0 && (nowMs - sLastCheckMs) < ttlMs) {
        return sLastOk;
    }
    int st = 0, err = 0;
    /* Prefer unsandboxed local fuxi-anisetted proxy (127.0.0.1:6969/absinthe-healthz) so
     * sandboxed daemons like accountsd/cloudd/appstored never hit errno=1 (EPERM) on LAN. */
    NSData *body = fuxi_http_request_raw("127.0.0.1", 6969, "GET", "/absinthe-healthz", nil, 1000, 6, &st, &err);
    BOOL ok = (st == 200 && body.length > 0);
    if (!ok && (st == 0 || st == 404)) {
        char host[64] = {0};
        uint16_t port = 16969;
        fuxi_load_absinthe_relay(host, sizeof(host), &port);
        body = fuxi_http_request_raw(host, port, "GET", "/healthz", nil, 2500, 3, &st, &err);
        ok = (st == 200 && body.length > 0);
    }
    sLastCheckMs = nowMs;
    sLastOk = ok;
    if (!ok) {
        os_log_error(gLog, "FuxiAppleID: absinthe relay /healthz unreachable (http=%d errno=%d)", st, err);
    } else {
        os_log_error(gLog, "FuxiAppleID: absinthe relay /healthz OK");
    }
    return ok;
}

static NSData *fuxi_relay_absinthe_sign(NSData *payload) {
    if (!payload) return nil;
    int st = 0, err = 0;
    NSData *sig = fuxi_http_request_raw("127.0.0.1", 6969, "POST", "/absinthe-sign", payload, 1500, 22, &st, &err);
    if (st == 200 && sig.length > 0) {
        return sig;
    }
    if (st == 0 || st == 404) {
        char host[64] = {0};
        uint16_t port = 16969;
        fuxi_load_absinthe_relay(host, sizeof(host), &port);
        sig = fuxi_http_request_raw(host, port, "POST", "/absinthe-sign", payload, 3000, 15, &st, &err);
        if (st == 200 && sig.length > 0) {
            return sig;
        }
    }
    os_log_error(gLog, "FuxiAppleID: AAAbsintheSigner relay sign failed (http=%d errno=%d)", st, err);
    return nil;
}

static void fuxi_aa_signer_sig_for_data(id self, SEL _cmd, NSData *data, void (^completion)(NSData *sig, NSError *err)) {
    (void)self;
    (void)_cmd;
    NSData *copy = [data copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *sig = fuxi_relay_absinthe_sign(copy);
        char inPreview[49] = {0};
        const uint8_t *inBytes = (const uint8_t *)copy.bytes;
        NSUInteger nPrev = copy.length < 24 ? copy.length : 24;
        for (NSUInteger i = 0; i < nPrev; ++i) {
            snprintf(inPreview + i * 2, 3, "%02x", inBytes[i]);
        }
        unsigned sigType = (sig.length > 0) ? ((const uint8_t *)sig.bytes)[0] : 0u;
        os_log_error(gLog, "FuxiAppleID: AAAbsintheSigner RELAY signed %lu bytes (hex=%{public}s) -> sigLen=%lu type=0x%02x",
               (unsigned long)copy.length, inPreview, (unsigned long)sig.length, sigType);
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
    return @"LQPF2FPNR6";
}

static id fuxi_aa_response_init(id self, SEL _cmd, NSHTTPURLResponse *httpResp, NSData *data, BOOL isPlist) {
    auto orig = (id (*)(id, SEL, NSHTTPURLResponse *, NSData *, BOOL))gOrigAaResponseInit;
    id r = orig(self, _cmd, httpResp, data, isPlist);
    if (httpResp) {
        NSString *urlStr = httpResp.URL.absoluteString ?: @"(nil)";
        long code = (long)httpResp.statusCode;
        NSString *fullPreview = @"";
        if (data.length > 0 && data.length < 4096) {
            fullPreview = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"<binary>";
            fullPreview = [[fullPreview stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                           stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
        }
        NSString *preview = (fullPreview.length > 440) ? [fullPreview substringToIndex:440] : fullPreview;
        NSString *reason = httpResp.allHeaderFields[@"x-apple-reason-code"]
            ?: httpResp.allHeaderFields[@"X-Apple-Reason-Code"] ?: @"";
        os_log_error(gLog, "FuxiAppleID: AAResponse status=%ld reason=%{public}@ url=%{public}@ len=%lu body=%{public}@",
               code, reason, urlStr, (unsigned long)data.length, preview);
        if (code != 200 && fullPreview.length > 440) {
            for (NSUInteger off = 440; off < fullPreview.length && off < 1760; off += 440) {
                NSUInteger take = MIN((NSUInteger)440, fullPreview.length - off);
                NSString *chunk = [fullPreview substringWithRange:NSMakeRange(off, take)];
                os_log_error(gLog, "FuxiAppleID: AAResponse body[%lu]: %{public}@",
                       (unsigned long)off, chunk);
            }
        }
    }
    return r;
}

// ============================================================================
// System-wide AuthKit Anisette (AKAnisetteProvisioningController + AKAppleIDSession)
// ============================================================================
static IMP gOrigAkAniErr, gOrigAkAniComp, gOrigAkAniReqErr, gOrigAkAniReqComp;
static IMP gOrigAkFetchErr, gOrigAkFetchComp, gOrigAkPrivFetchErr, gOrigAkPrivFetchComp;
static IMP gOrigAkNativeRinfo, gOrigAkNativeDsid, gOrigAkNativeBaa, gOrigAkNativeVmExempt;
static IMP gOrigAkNatFetch, gOrigAkNatProv, gOrigAkNatSync, gOrigAkNatErase, gOrigAkNatLegacy, gOrigAkNatAttReq;
static IMP gOrigAkDevStrongId, gOrigAkShouldExclBaa, gOrigAkBaaUpdate, gOrigAkBaaAllHdrs;
static IMP gOrigAiasReqWithUrl;
static IMP gOrigAkSessGenTask, gOrigAkSessGenReq;
static IMP gOrigNsDataTask, gOrigNsDataTaskComp, gOrigNsLocalDataTask, gOrigNsLocalDataTaskComp, gOrigAaDevProvAdd;
static BOOL gHookedAkAniErr, gHookedAkAniComp, gHookedAkAniReqErr, gHookedAkAniReqComp;
static BOOL gHookedAkFetchErr, gHookedAkFetchComp, gHookedAkPrivFetchErr, gHookedAkPrivFetchComp;
static BOOL gHookedAkNativeRinfo, gHookedAkNativeDsid, gHookedAkNativeBaa, gHookedAkNativeVmExempt;
static BOOL gHookedAkNatFetch, gHookedAkNatProv, gHookedAkNatSync, gHookedAkNatErase, gHookedAkNatLegacy, gHookedAkNatAttReq;
static BOOL gHookedAkDevStrongId, gHookedAkShouldExclBaa, gHookedAkBaaUpdate, gHookedAkBaaAllHdrs;
static BOOL gHookedAiasReqWithUrl;
static BOOL gHookedAkSessGenTask, gHookedAkSessGenReq;
static BOOL gHookedNsDataTask, gHookedNsDataTaskComp, gHookedNsLocalDataTask, gHookedNsLocalDataTaskComp, gHookedAaDevProvAdd;

static NSString *const kFuxiMdLuFallback = @"53B61E30966EFBBD6F15539294FF5FA753B61E30966EFBBD6F15539294FF5FA7";
static NSString *const kFuxiClientInfoFallback = @"<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>";

static NSString *fuxi_ani_gsa_client_info(NSDictionary *ani) {
    NSString *ci = ani[@"X-Redwood-GSA-Client-Info"];
    if ([ci isKindOfClass:NSString.class] && ci.length > 0) return ci;
    ci = ani[@"X-MMe-Client-Info"];
    if ([ci isKindOfClass:NSString.class] && ci.length > 0) return ci;
    return kFuxiClientInfoFallback;
}

static NSString *fuxi_ani_gsa_device_id(NSDictionary *ani) {
    NSString *did = ani[@"X-Redwood-GSA-Device-Id"];
    if ([did isKindOfClass:NSString.class] && did.length > 0) return did;
    did = ani[@"X-Mme-Device-Id"];
    if ([did isKindOfClass:NSString.class] && did.length > 0) return did;
    return nil;
}

static void fuxi_strip_baa_keys(NSMutableDictionary *dict) {
    if (!dict) return;
    for (id k in [dict.allKeys copy]) {
        if (![k isKindOfClass:NSString.class]) continue;
        NSString *lk = [(NSString *)k lowercaseString];
        if ([lk hasPrefix:@"x-apple-baa"] || [lk isEqualToString:@"x-apple-i-device-type"]) {
            [dict removeObjectForKey:k];
        }
    }
}

static void fuxi_set_ci_dict_value(NSMutableDictionary *dict, NSString *canonicalKey, id value) {
    if (!dict || !canonicalKey || !value) return;
    NSString *target = canonicalKey.lowercaseString;
    for (id k in [dict.allKeys copy]) {
        if ([k isKindOfClass:NSString.class] && [[(NSString *)k lowercaseString] isEqualToString:target] &&
            ![(NSString *)k isEqualToString:canonicalKey]) {
            [dict removeObjectForKey:k];
        }
    }
    dict[canonicalKey] = value;
}

static id fuxi_get_ci_dict_value(NSDictionary *dict, NSString *key) {
    if (!dict || !key) return nil;
    id exact = dict[key];
    if (exact) return exact;
    NSString *target = key.lowercaseString;
    for (id k in dict.allKeys) {
        if ([k isKindOfClass:NSString.class] && [[(NSString *)k lowercaseString] isEqualToString:target]) {
            return dict[k];
        }
    }
    return nil;
}

static void fuxi_patch_gsa_header_dict(NSMutableDictionary *m, NSDictionary *ani, BOOL isGsa, BOOL isIcloudSetup) {
    if (!m) return;
    fuxi_strip_baa_keys(m);
    NSString *mdLu = ani[@"X-Apple-I-MD-LU"] ?: kFuxiMdLuFallback;
    NSString *clientInfo = fuxi_ani_gsa_client_info(ani);
    NSString *devId = fuxi_ani_gsa_device_id(ani);
    NSString *srlNo = [ani[@"X-Apple-I-SRL-NO"] isKindOfClass:NSString.class]
        ? (NSString *)ani[@"X-Apple-I-SRL-NO"] : nil;
    if (ani) {
        if (ani[@"X-Apple-I-MD"]) fuxi_set_ci_dict_value(m, @"X-Apple-I-MD", ani[@"X-Apple-I-MD"]);
        if (ani[@"X-Apple-I-MD-M"]) fuxi_set_ci_dict_value(m, @"X-Apple-I-MD-M", ani[@"X-Apple-I-MD-M"]);
        if (ani[@"X-Apple-I-MD-RINFO"]) fuxi_set_ci_dict_value(m, @"X-Apple-I-MD-RINFO", ani[@"X-Apple-I-MD-RINFO"]);
    }
    fuxi_set_ci_dict_value(m, @"X-Apple-I-MD-LU", mdLu);
    if (isGsa || isIcloudSetup) {
        if (srlNo.length > 0) fuxi_set_ci_dict_value(m, @"X-Apple-I-SRL-NO", srlNo);
        fuxi_set_ci_dict_value(m, @"X-MMe-Client-Info", clientInfo);
        if (devId) {
            fuxi_set_ci_dict_value(m, @"X-Mme-Device-Id", devId);
            fuxi_set_ci_dict_value(m, @"X-Apple-I-Provisioning-Device-Id", devId);
            if (isIcloudSetup) {
                fuxi_set_ci_dict_value(m, @"Device-UDID", devId);
                fuxi_set_ci_dict_value(m, @"X-Apple-Device-Id", devId);
                if (fuxi_get_ci_dict_value(m, @"X-Client-UDID") != nil) {
                    fuxi_set_ci_dict_value(m, @"X-Client-UDID", devId);
                }
            }
        }
        if (isIcloudSetup && ani[@"X-Apple-I-MD"] && ani[@"X-Apple-I-MD-M"]) {
            fuxi_set_ci_dict_value(m, @"X-Apple-MD", ani[@"X-Apple-I-MD"]);
            fuxi_set_ci_dict_value(m, @"X-Apple-MD-M", ani[@"X-Apple-I-MD-M"]);
        }
    }
}

static IMP gOrigAaAddDevId, gOrigAaCtxAppleIdHdrs, gOrigAaCtxAbsintheHdrs;
static BOOL gHookedAaAddDevId, gHookedAaCtxAppleIdHdrs, gHookedAaCtxAbsintheHdrs;

static void fuxi_align_icloud_mreq(NSMutableURLRequest *mreq) {
    if (!mreq || !mreq.URL || !(gRoles & kRoleAnisette) || !fuxi_proc_wants_icloud_align()) return;
    if (!fuxi_host_is_icloud(mreq.URL.host ?: @"")) return;
    NSDictionary *ani = fuxi_fetch_anisette();
    if (!ani) return;
    NSString *clientInfo = fuxi_ani_gsa_client_info(ani);
    NSString *devId = fuxi_ani_gsa_device_id(ani);
    NSString *mdLu = ani[@"X-Apple-I-MD-LU"] ?: kFuxiMdLuFallback;
    NSString *srlNo = [ani[@"X-Apple-I-SRL-NO"] isKindOfClass:NSString.class]
        ? (NSString *)ani[@"X-Apple-I-SRL-NO"] : nil;
    NSMutableDictionary *hdrs = mreq.allHTTPHeaderFields
        ? [mreq.allHTTPHeaderFields mutableCopy] : [NSMutableDictionary dictionary];
    fuxi_strip_baa_keys(hdrs);
    fuxi_set_ci_dict_value(hdrs, @"X-MMe-Client-Info", clientInfo);
    fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-MD-LU", mdLu);
    if (srlNo.length > 0) fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-SRL-NO", srlNo);
    if (devId) {
        fuxi_set_ci_dict_value(hdrs, @"X-Mme-Device-Id", devId);
        fuxi_set_ci_dict_value(hdrs, @"Device-UDID", devId);
        fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-Provisioning-Device-Id", devId);
        fuxi_set_ci_dict_value(hdrs, @"X-Apple-Device-Id", devId);
        if (fuxi_get_ci_dict_value(hdrs, @"X-Client-UDID") != nil) {
            fuxi_set_ci_dict_value(hdrs, @"X-Client-UDID", devId);
        }
    }
    if (ani[@"X-Apple-I-MD"]) fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-MD", ani[@"X-Apple-I-MD"]);
    if (ani[@"X-Apple-I-MD-M"]) fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-MD-M", ani[@"X-Apple-I-MD-M"]);
    if (ani[@"X-Apple-I-MD-RINFO"]) fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-MD-RINFO", ani[@"X-Apple-I-MD-RINFO"]);
    NSString *urlStr = mreq.URL.absoluteString ?: @"";
    if ([urlStr containsString:@"/setup/signin/v2/login"] || [urlStr containsString:@"/setup/iosbuddy/"]) {
        if (ani[@"X-Apple-I-MD"] && ani[@"X-Apple-I-MD-M"]) {
            fuxi_set_ci_dict_value(hdrs, @"X-Apple-MD", ani[@"X-Apple-I-MD"]);
            fuxi_set_ci_dict_value(hdrs, @"X-Apple-MD-M", ani[@"X-Apple-I-MD-M"]);
        }
    }
    mreq.allHTTPHeaderFields = hdrs;
}

static void fuxi_aa_add_devid_hdr(id self, SEL _cmd) {
    if (gOrigAaAddDevId) ((void (*)(id, SEL))gOrigAaAddDevId)(self, _cmd);
    if ([self isKindOfClass:NSMutableURLRequest.class]) {
        fuxi_align_icloud_mreq((NSMutableURLRequest *)self);
    }
}

static void fuxi_aa_ctx_absinthe_hdrs(id self, SEL _cmd, id data, id flowID,
                                      void (^completion)(NSDictionary *, NSError *)) {
    auto orig = (void (*)(id, SEL, id, id, void (^)(NSDictionary *, NSError *)))gOrigAaCtxAbsintheHdrs;
    if (!orig) {
        if (completion) completion(nil, nil);
        return;
    }
    if (!completion) {
        orig(self, _cmd, data, flowID, completion);
        return;
    }
    /* Match Redwood inject_store26.m: when no LAN Absinthe relay is reachable,
     * short-circuit asynchronously with (nil, nil) instead of entering orig()
     * (which either injects poison X-MMe-Nas-E: -42184 or stalls 60s when
     * AAAbsintheSigner returns nil). */
    if (!fuxi_absinthe_relay_reachable()) {
        os_log_error(gLog, "FuxiAppleID: AAURLSessionContext skip local Absinthe (relay unreachable; omit X-MMe-Nas-E)");
        void (^cb)(NSDictionary *, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb(nil, nil);
        });
        return;
    }
    void (^cb)(NSDictionary *, NSError *) = [completion copy];
    orig(self, _cmd, data, flowID, ^(NSDictionary *hdrsIn, NSError *err) {
        if (hdrsIn && hdrsIn.count > 0) {
            NSMutableDictionary *clean = [hdrsIn mutableCopy];
            BOOL stripped = NO;
            for (id k in [clean.allKeys copy]) {
                if ([k isKindOfClass:NSString.class] &&
                    [[(NSString *)k lowercaseString] isEqualToString:@"x-mme-nas-e"]) {
                    [clean removeObjectForKey:k];
                    stripped = YES;
                }
            }
            if (stripped) {
                os_log_error(gLog, "FuxiAppleID: stripped poison X-MMe-Nas-E header in AAURLSessionContext");
                cb(clean.count > 0 ? [clean copy] : nil, nil);
                return;
            }
            NSArray *ks = [hdrsIn.allKeys sortedArrayUsingSelector:@selector(compare:)];
            os_log_error(gLog, "FuxiAppleID: AAURLSessionContext Absinthe hdrs OK keys=%{public}@ err=%{public}@",
                         [ks componentsJoinedByString:@","], err.description ?: @"(nil)");
        } else {
            os_log_error(gLog, "FuxiAppleID: AAURLSessionContext Absinthe hdrs empty err=%{public}@",
                         err.description ?: @"(nil)");
        }
        cb(hdrsIn, err);
    });
}

static void fuxi_aa_ctx_appleid_hdrs(id self, SEL _cmd, id session, id task, id response,
                                     void (^completionHandler)(BOOL, NSDictionary *)) {
    auto orig = (void (*)(id, SEL, id, id, id, void (^)(BOOL, NSDictionary *)))gOrigAaCtxAppleIdHdrs;
    if (!orig) {
        if (completionHandler) completionHandler(NO, nil);
        return;
    }
    NSURL *u = nil;
    if ([task respondsToSelector:@selector(currentRequest)]) {
        NSURLRequest *r = ((id (*)(id, SEL))objc_msgSend)(task, @selector(currentRequest));
        if ([r isKindOfClass:NSURLRequest.class]) u = r.URL;
    }
    if (!u && [task respondsToSelector:@selector(originalRequest)]) {
        NSURLRequest *r = ((id (*)(id, SEL))objc_msgSend)(task, @selector(originalRequest));
        if ([r isKindOfClass:NSURLRequest.class]) u = r.URL;
    }
    if (!fuxi_proc_wants_icloud_align() || !u || !fuxi_host_is_icloud(u.host ?: @"") || !completionHandler) {
        orig(self, _cmd, session, task, response, completionHandler);
        return;
    }
    void (^cb)(BOOL, NSDictionary *) = [completionHandler copy];
    orig(self, _cmd, session, task, response, ^(BOOL shouldRetry, NSDictionary *hdrsIn) {
        if (shouldRetry && (gRoles & kRoleAnisette)) {
            NSDictionary *ani = fuxi_fetch_anisette();
            if (ani) {
                NSMutableDictionary *m = hdrsIn ? [hdrsIn mutableCopy] : [NSMutableDictionary dictionary];
                fuxi_patch_gsa_header_dict(m, ani, NO, YES);
                cb(shouldRetry, [m copy]);
                return;
            }
        }
        cb(shouldRetry, hdrsIn);
    });
}

static NSURLRequest *fuxi_apply_wire_headers(NSURLRequest *req) {
    if (!req || !req.URL) return req;
    NSString *host = req.URL.host ?: @"";
    NSString *urlStr = req.URL.absoluteString ?: @"";
    BOOL isGsa = fuxi_host_is_gsa(host, urlStr);
    BOOL isSetup = (fuxi_proc_wants_icloud_align() && fuxi_host_is_icloud(host)) ||
                   [urlStr containsString:@"/setup/signin/v2/login"] ||
                   [urlStr containsString:@"/setup/prefpane/"] ||
                   [urlStr containsString:@"/setup/iosbuddy/"] ||
                   [urlStr containsString:@"/setup/authenticate"] ||
                   [urlStr containsString:@"absinthe"];
    if (!isGsa && !isSetup) return req;
    if ([urlStr containsString:@"/GsService2/lookup"] ||
        [urlStr containsString:@"midStartProvisioning"] ||
        [urlStr containsString:@"midFinishProvisioning"]) {
        return req;
    }

    NSMutableURLRequest *mreq = [req isKindOfClass:NSMutableURLRequest.class]
        ? (NSMutableURLRequest *)req : [req mutableCopy];
    int cpdPatched = 0;
    NSString *cpdKeysStr = @"";
    NSDictionary *ani = (gRoles & kRoleAnisette) ? fuxi_fetch_anisette() : nil;
    if (ani) {
        NSString *md = ani[@"X-Apple-I-MD"];
        NSString *mdm = ani[@"X-Apple-I-MD-M"];
        NSString *rinfo = ani[@"X-Apple-I-MD-RINFO"];
        NSString *devId = fuxi_ani_gsa_device_id(ani);
        NSString *mdLu = ani[@"X-Apple-I-MD-LU"] ?: kFuxiMdLuFallback;
        NSString *clientInfo = fuxi_ani_gsa_client_info(ani);
        NSString *srlNo = [ani[@"X-Apple-I-SRL-NO"] isKindOfClass:NSString.class]
            ? (NSString *)ani[@"X-Apple-I-SRL-NO"] : nil;

        NSMutableDictionary *hdrs = mreq.allHTTPHeaderFields
            ? [mreq.allHTTPHeaderFields mutableCopy] : [NSMutableDictionary dictionary];
        fuxi_patch_gsa_header_dict(hdrs, ani, isGsa, isSetup);
        if (isGsa) {
            fuxi_set_ci_dict_value(hdrs, @"X-Apple-I-Client-Time", fuxi_iso_utc_now());
        }
        mreq.allHTTPHeaderFields = hdrs;

        if (isGsa && mreq.HTTPBody.length > 0 && mreq.HTTPBody.length < 65536) {
            NSPropertyListFormat fmt = NSPropertyListXMLFormat_v1_0;
            id plist = [NSPropertyListSerialization propertyListWithData:mreq.HTTPBody
                                                                 options:NSPropertyListMutableContainersAndLeaves
                                                                  format:&fmt
                                                                   error:nil];
            if ([plist isKindOfClass:NSMutableDictionary.class]) {
                NSMutableDictionary *root = (NSMutableDictionary *)plist;
                id reqDict = root[@"Request"];
                if ([reqDict isKindOfClass:NSMutableDictionary.class]) {
                    id cpdObj = reqDict[@"cpd"];
                    if ([cpdObj isKindOfClass:NSMutableDictionary.class]) {
                        NSMutableDictionary *cpd = (NSMutableDictionary *)cpdObj;
                        fuxi_strip_baa_keys(cpd);
                        if (md) fuxi_set_ci_dict_value(cpd, @"X-Apple-I-MD", md);
                        if (mdm) fuxi_set_ci_dict_value(cpd, @"X-Apple-I-MD-M", mdm);
                        if (rinfo) {
                            id prevRinfo = fuxi_get_ci_dict_value(cpd, @"X-Apple-I-MD-RINFO");
                            id rinfoVal = [prevRinfo isKindOfClass:NSNumber.class]
                                ? @((unsigned long long)strtoull(rinfo.UTF8String, NULL, 10))
                                : (id)rinfo;
                            fuxi_set_ci_dict_value(cpd, @"X-Apple-I-MD-RINFO", rinfoVal);
                        }
                        if (devId) {
                            fuxi_set_ci_dict_value(cpd, @"X-Mme-Device-Id", devId);
                            if (fuxi_get_ci_dict_value(cpd, @"X-Apple-I-Provisioning-Device-Id") != nil) {
                                fuxi_set_ci_dict_value(cpd, @"X-Apple-I-Provisioning-Device-Id", devId);
                            }
                        }
                        fuxi_set_ci_dict_value(cpd, @"X-Apple-I-MD-LU", mdLu);
                        if (srlNo.length > 0) fuxi_set_ci_dict_value(cpd, @"X-Apple-I-SRL-NO", srlNo);
                        fuxi_set_ci_dict_value(cpd, @"X-Apple-I-Client-Time", fuxi_iso_utc_now());
                        if (fuxi_get_ci_dict_value(cpd, @"X-MMe-Client-Info") != nil) {
                            fuxi_set_ci_dict_value(cpd, @"X-MMe-Client-Info", clientInfo);
                        }
                        NSArray *cks = [cpd.allKeys sortedArrayUsingSelector:@selector(compare:)];
                        cpdKeysStr = [cks componentsJoinedByString:@","];
                        cpdPatched = 1;
                    }
                }
                if (cpdPatched) {
                    NSData *newBody = [NSPropertyListSerialization dataWithPropertyList:root
                                                                                 format:fmt
                                                                                options:0
                                                                                  error:nil];
                    if (newBody.length > 0) {
                        mreq.HTTPBody = newBody;
                        for (NSString *k in (mreq.allHTTPHeaderFields ?: @{}).allKeys) {
                            if ([k.lowercaseString isEqualToString:@"content-length"]) {
                                [mreq setValue:[NSString stringWithFormat:@"%lu", (unsigned long)newBody.length]
                                    forHTTPHeaderField:k];
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    NSDictionary *hdrs = mreq.allHTTPHeaderFields ?: @{};
    NSString *sig = hdrs[@"X-Apple-ActionSignature"];
    os_log_error(gLog, "FuxiAppleID: WireReq(%s) method=%{public}@ bodyLen=%lu cpd=%d mdLen=%lu mdmLen=%lu rinfo=%{public}@ dev=%{public}@ sigLen=%lu ci=%{public}@ url=%{public}@ cpdKeys=%{public}@",
           isGsa ? "gsa" : "setup",
           mreq.HTTPMethod ?: @"GET",
           (unsigned long)mreq.HTTPBody.length,
           cpdPatched,
           (unsigned long)[hdrs[@"X-Apple-I-MD"] length],
           (unsigned long)[hdrs[@"X-Apple-I-MD-M"] length],
           hdrs[@"X-Apple-I-MD-RINFO"] ?: @"",
           hdrs[@"X-Mme-Device-Id"] ?: @"",
           (unsigned long)sig.length,
           hdrs[@"X-MMe-Client-Info"] ?: @"",
           urlStr,
           cpdKeysStr);
    return mreq;
}

static void fuxi_capture_buy_request(NSURLRequest *req);

static NSURLSessionDataTask *fuxi_ns_data_task(id self, SEL _cmd, NSURLRequest *req) {
    fuxi_capture_buy_request(req);
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *))gOrigNsDataTask)(self, _cmd, patched);
}

static NSURLSessionDataTask *fuxi_ns_data_task_comp(id self, SEL _cmd, NSURLRequest *req,
                                                    void (^completion)(NSData *, NSURLResponse *, NSError *)) {
    fuxi_capture_buy_request(req);
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))gOrigNsDataTaskComp)(self, _cmd, patched, completion);
}

static NSURLSessionDataTask *fuxi_ns_local_data_task(id self, SEL _cmd, NSURLRequest *req) {
    fuxi_capture_buy_request(req);
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *))gOrigNsLocalDataTask)(self, _cmd, patched);
}

static NSURLSessionDataTask *fuxi_ns_local_data_task_comp(id self, SEL _cmd, NSURLRequest *req,
                                                          void (^completion)(NSData *, NSURLResponse *, NSError *)) {
    fuxi_capture_buy_request(req);
    NSURLRequest *patched = fuxi_apply_wire_headers(req);
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))gOrigNsLocalDataTaskComp)(self, _cmd, patched, completion);
}

static void fuxi_aa_dev_prov_add(id self, SEL _cmd, NSMutableURLRequest *req, BOOL sendEmpty) {
    (void)self;
    (void)_cmd;
    (void)sendEmpty;
    NSDictionary *ani = fuxi_fetch_anisette();
    if (ani && req) {
        if (ani[@"X-Apple-I-MD"]) [req setValue:ani[@"X-Apple-I-MD"] forHTTPHeaderField:@"X-Apple-I-MD"];
        if (ani[@"X-Apple-I-MD-M"]) [req setValue:ani[@"X-Apple-I-MD-M"] forHTTPHeaderField:@"X-Apple-I-MD-M"];
        if (ani[@"X-Apple-I-MD-RINFO"]) [req setValue:ani[@"X-Apple-I-MD-RINFO"] forHTTPHeaderField:@"X-Apple-I-MD-RINFO"];
        NSString *devId = fuxi_ani_gsa_device_id(ani);
        if (devId) [req setValue:devId forHTTPHeaderField:@"X-Mme-Device-Id"];
        [req setValue:(ani[@"X-Apple-I-MD-LU"] ?: kFuxiMdLuFallback)
            forHTTPHeaderField:@"X-Apple-I-MD-LU"];
        os_log(gLog, "FuxiAppleID: AADeviceProvisioningSession injected Redwood ADI");
        return;
    }
    ((void (*)(id, SEL, NSMutableURLRequest *, BOOL))gOrigAaDevProvAdd)(self, _cmd, req, sendEmpty);
}

static id fuxi_make_ak_anisette_data(NSDictionary **outDict) {
    NSDictionary *ani = fuxi_fetch_anisette();
    if (outDict) *outDict = ani;
    if (!ani) return nil;
    Class cls = objc_getClass("AKAnisetteData");
    if (!cls) return nil;
    id obj = [[cls alloc] init];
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

static id fuxi_make_ak_baa_attestation_data(NSDictionary *ani) {
    if (!ani) ani = fuxi_fetch_anisette();
    if (!ani) return nil;
    Class cls = objc_getClass("AKBAAAttestationData");
    if (!cls) return nil;
    id baa = [[cls alloc] init];
    if (!baa) return nil;
    NSString *mid = ani[@"X-Apple-I-MD-M"];
    NSString *otp = ani[@"X-Apple-I-MD"];
    NSString *rinfoStr = ani[@"X-Apple-I-MD-RINFO"] ?: @"17106176";
    unsigned long long rinfo = strtoull(rinfoStr.UTF8String, NULL, 10);
    if (mid && [baa respondsToSelector:sel_registerName("setMachineID:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(baa, sel_registerName("setMachineID:"), mid);
    }
    if (otp && [baa respondsToSelector:sel_registerName("setOneTimePassword:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(baa, sel_registerName("setOneTimePassword:"), otp);
    }
    if ([baa respondsToSelector:sel_registerName("setRoutingInfo:")]) {
        ((void (*)(id, SEL, unsigned long long))objc_msgSend)(baa, sel_registerName("setRoutingInfo:"), rinfo);
    }
    if ([baa respondsToSelector:sel_registerName("setClientOrHostExcludesBAA:")]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(baa, sel_registerName("setClientOrHostExcludesBAA:"), YES);
    }
    return baa;
}

static id fuxi_ak_native_rinfo(id self, SEL _cmd, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log_error(gLog, "FuxiAppleID: AKNativeAnisetteService(rinfo) -> Redwood OK");
        return d;
    }
    return ((id (*)(id, SEL, NSError **))gOrigAkNativeRinfo)(self, _cmd, err);
}

static id fuxi_ak_native_dsid(id self, SEL _cmd, uint64_t dsid, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log_error(gLog, "FuxiAppleID: AKNativeAnisetteService(dsid=%llu) -> Redwood OK", (unsigned long long)dsid);
        return d;
    }
    return ((id (*)(id, SEL, uint64_t, NSError **))gOrigAkNativeDsid)(self, _cmd, dsid, err);
}

static void fuxi_ak_native_should_baa(id self, SEL _cmd, void (^completion)(BOOL)) {
    (void)self;
    (void)_cmd;
    os_log_error(gLog, "FuxiAppleID: AKNativeAnisetteService(_shouldAddBAAV1Headers) -> NO");
    if (completion) completion(NO);
}

static BOOL fuxi_ak_native_vm_baa_exempt(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

static BOOL fuxi_ak_device_strong_id(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return NO;
}

static void fuxi_ak_should_exclude_baa(id self, SEL _cmd, id procName, id hostName, void (^completion)(BOOL, NSError *)) {
    (void)self; (void)_cmd; (void)procName; (void)hostName;
    if (completion) {
        void (^cb)(BOOL, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ cb(YES, nil); });
    }
}

static void fuxi_ak_nat_fetch(id self, SEL _cmd, BOOL prov, void (^completion)(id, NSError *)) {
    if (completion) {
        void (^cb)(id, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            id d = fuxi_make_ak_anisette_data(NULL);
            if (d) { cb(d, nil); return; }
            if (gOrigAkNatFetch) ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkNatFetch)(self, _cmd, prov, cb);
            else cb(nil, nil);
        });
        return;
    }
    if (gOrigAkNatFetch) ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkNatFetch)(self, _cmd, prov, completion);
}

static void fuxi_ak_nat_prov(id self, SEL _cmd, void (^completion)(BOOL, NSError *)) {
    if (completion) {
        void (^cb)(BOOL, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (fuxi_fetch_anisette() != nil) { cb(YES, nil); return; }
            if (gOrigAkNatProv) ((void (*)(id, SEL, void (^)(BOOL, NSError *)))gOrigAkNatProv)(self, _cmd, cb);
            else cb(NO, nil);
        });
        return;
    }
    if (gOrigAkNatProv) ((void (*)(id, SEL, void (^)(BOOL, NSError *)))gOrigAkNatProv)(self, _cmd, completion);
}

static void fuxi_ak_nat_sync(id self, SEL _cmd, id simData, void (^completion)(BOOL, NSError *)) {
    if (completion) {
        void (^cb)(BOOL, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (fuxi_fetch_anisette() != nil) {
                os_log_error(gLog, "FuxiAppleID: AKNativeAnisetteService(sync) -> OK (preserve MID)");
                cb(YES, nil);
                return;
            }
            if (gOrigAkNatSync) ((void (*)(id, SEL, id, void (^)(BOOL, NSError *)))gOrigAkNatSync)(self, _cmd, simData, cb);
            else cb(NO, nil);
        });
        return;
    }
    if (gOrigAkNatSync) ((void (*)(id, SEL, id, void (^)(BOOL, NSError *)))gOrigAkNatSync)(self, _cmd, simData, completion);
}

static void fuxi_ak_nat_erase(id self, SEL _cmd, void (^completion)(BOOL, NSError *)) {
    if (completion) {
        void (^cb)(BOOL, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (fuxi_trigger_anisette_reprovision("nat_erase")) { cb(YES, nil); return; }
            if (gOrigAkNatErase) ((void (*)(id, SEL, void (^)(BOOL, NSError *)))gOrigAkNatErase)(self, _cmd, cb);
            else cb(NO, nil);
        });
        return;
    }
    if (gOrigAkNatErase) ((void (*)(id, SEL, void (^)(BOOL, NSError *)))gOrigAkNatErase)(self, _cmd, completion);
}

static void fuxi_ak_nat_legacy(id self, SEL _cmd, id dsid, void (^completion)(id, NSError *)) {
    if (completion) {
        void (^cb)(id, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            id d = fuxi_make_ak_anisette_data(NULL);
            if (d) { cb(d, nil); return; }
            if (gOrigAkNatLegacy) ((void (*)(id, SEL, id, void (^)(id, NSError *)))gOrigAkNatLegacy)(self, _cmd, dsid, cb);
            else cb(nil, nil);
        });
        return;
    }
    if (gOrigAkNatLegacy) ((void (*)(id, SEL, id, void (^)(id, NSError *)))gOrigAkNatLegacy)(self, _cmd, dsid, completion);
}

static void fuxi_ak_nat_att_req(id self, SEL _cmd, id reqData, void (^completion)(id, NSError *)) {
    if (completion) {
        void (^cb)(id, NSError *) = [completion copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            id baa = fuxi_make_ak_baa_attestation_data(nil);
            if (baa) { cb(baa, nil); return; }
            if (gOrigAkNatAttReq) ((void (*)(id, SEL, id, void (^)(id, NSError *)))gOrigAkNatAttReq)(self, _cmd, reqData, cb);
            else cb(nil, nil);
        });
        return;
    }
    if (gOrigAkNatAttReq) ((void (*)(id, SEL, id, void (^)(id, NSError *)))gOrigAkNatAttReq)(self, _cmd, reqData, completion);
}

static void fuxi_ak_baa_update(id self, SEL _cmd, id anisetteData) {
    id useData = anisetteData;
    if (!useData) {
        useData = fuxi_make_ak_anisette_data(NULL);
    }
    if (gOrigAkBaaUpdate) {
        ((void (*)(id, SEL, id))gOrigAkBaaUpdate)(self, _cmd, useData);
    }
    if ([self respondsToSelector:sel_registerName("setClientOrHostExcludesBAA:")]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, sel_registerName("setClientOrHostExcludesBAA:"), YES);
    }
}

static NSDictionary *fuxi_ak_baa_all_hdrs(id self, SEL _cmd) {
    NSDictionary *orig = gOrigAkBaaAllHdrs ? ((NSDictionary *(*)(id, SEL))gOrigAkBaaAllHdrs)(self, _cmd) : nil;
    if ([orig isKindOfClass:NSDictionary.class] && orig[@"X-Apple-I-MD"] && orig[@"X-Apple-I-MD-M"]) {
        NSMutableDictionary *m = [orig mutableCopy];
        fuxi_strip_baa_keys(m);
        return m;
    }
    NSDictionary *ani = fuxi_fetch_anisette();
    if (!ani) return orig;
    NSMutableDictionary *m = [orig isKindOfClass:NSDictionary.class] ? [orig mutableCopy] : [NSMutableDictionary dictionary];
    fuxi_strip_baa_keys(m);
    if (ani[@"X-Apple-I-MD"]) m[@"X-Apple-I-MD"] = ani[@"X-Apple-I-MD"];
    if (ani[@"X-Apple-I-MD-M"]) m[@"X-Apple-I-MD-M"] = ani[@"X-Apple-I-MD-M"];
    if (ani[@"X-Apple-I-MD-RINFO"]) m[@"X-Apple-I-MD-RINFO"] = ani[@"X-Apple-I-MD-RINFO"];
    if (ani[@"X-Apple-I-MD-LU"]) m[@"X-Apple-I-MD-LU"] = ani[@"X-Apple-I-MD-LU"];
    return m;
}

static id fuxi_aias_request_with_url(id self, SEL _cmd, id url, id data, id clientInfo,
                                     id proxiedClientInfo, id companionClientInfo,
                                     id teamId, id clientId, id additionalHeaders) {
    auto orig = (id (*)(id, SEL, id, id, id, id, id, id, id, id))gOrigAiasReqWithUrl;
    id effData = data;
    id effClientInfo = clientInfo;
    id effAddHdrs = additionalHeaders;
    if ([url isKindOfClass:NSURL.class]) {
        NSString *urlStr = [(NSURL *)url absoluteString] ?: @"";
        NSString *host = [(NSURL *)url host] ?: @"";
        if ([host hasSuffix:@"gsa.apple.com"] || [urlStr containsString:@"/grandslam/GsService2"]) {
            NSDictionary *ani = fuxi_fetch_anisette();
            NSString *gsaCi = fuxi_ani_gsa_client_info(ani);
            NSString *gsaDevId = fuxi_ani_gsa_device_id(ani);
            if (ani && gsaCi.length > 0 && gsaDevId.length > 0) {
                effClientInfo = gsaCi;
                NSMutableDictionary *mHdrs = [additionalHeaders isKindOfClass:NSDictionary.class]
                    ? [(NSDictionary *)additionalHeaders mutableCopy] : [NSMutableDictionary dictionary];
                fuxi_patch_gsa_header_dict(mHdrs, ani, YES, NO);
                effAddHdrs = [mHdrs copy];
                if ([data isKindOfClass:NSDictionary.class]) {
                    NSDictionary *dd = (NSDictionary *)data;
                    id cpdObj = dd[@"cpd"];
                    if ([cpdObj isKindOfClass:NSDictionary.class]) {
                        NSMutableDictionary *mData = [dd mutableCopy];
                        NSMutableDictionary *mCpd = [(NSDictionary *)cpdObj mutableCopy];
                        fuxi_strip_baa_keys(mCpd);
                        if (ani[@"X-Apple-I-MD"]) fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-MD", ani[@"X-Apple-I-MD"]);
                        if (ani[@"X-Apple-I-MD-M"]) fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-MD-M", ani[@"X-Apple-I-MD-M"]);
                        NSString *rinfo = ani[@"X-Apple-I-MD-RINFO"];
                        if (rinfo) {
                            id prev = fuxi_get_ci_dict_value(mCpd, @"X-Apple-I-MD-RINFO");
                            id rv = [prev isKindOfClass:NSNumber.class]
                                ? @((unsigned long long)strtoull(rinfo.UTF8String, NULL, 10)) : (id)rinfo;
                            fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-MD-RINFO", rv);
                        }
                        fuxi_set_ci_dict_value(mCpd, @"X-Mme-Device-Id", gsaDevId);
                        if (fuxi_get_ci_dict_value(mCpd, @"X-Apple-I-Provisioning-Device-Id") != nil) {
                            fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-Provisioning-Device-Id", gsaDevId);
                        }
                        if (fuxi_get_ci_dict_value(mCpd, @"X-MMe-Client-Info") != nil) {
                            fuxi_set_ci_dict_value(mCpd, @"X-MMe-Client-Info", gsaCi);
                        }
                        fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-MD-LU", ani[@"X-Apple-I-MD-LU"] ?: kFuxiMdLuFallback);
                        fuxi_set_ci_dict_value(mCpd, @"X-Apple-I-SRL-NO", ani[@"X-Apple-I-SRL-NO"] ?: @"0");
                        mData[@"cpd"] = [mCpd copy];
                        effData = [mData copy];
                    }
                }
                os_log_error(gLog, "FuxiAppleID: AIASSession aligned GSA identity dev=%{public}@ url=%{public}@", gsaDevId, urlStr);
            }
        }
    }
    return orig ? orig(self, _cmd, url, effData, effClientInfo, proxiedClientInfo,
                       companionClientInfo, teamId, clientId, effAddHdrs) : nil;
}

static id fuxi_ak_ani_err(id self, SEL _cmd, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(sync) -> Redwood OK");
        return d;
    }
    return ((id (*)(id, SEL, NSError **))gOrigAkAniErr)(self, _cmd, err);
}

static void fuxi_ak_ani_comp(id self, SEL _cmd, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(async) -> Redwood OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, void (^)(id, NSError *)))gOrigAkAniComp)(self, _cmd, completion);
}

static id fuxi_ak_ani_req_err(id self, SEL _cmd, NSURLRequest *req, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(req-sync) url=%{public}@ -> Redwood OK", req.URL.absoluteString ?: @"");
        return d;
    }
    return ((id (*)(id, SEL, NSURLRequest *, NSError **))gOrigAkAniReqErr)(self, _cmd, req, err);
}

static void fuxi_ak_ani_req_comp(id self, SEL _cmd, NSURLRequest *req, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(req-async) url=%{public}@ -> Redwood OK", req.URL.absoluteString ?: @"");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, NSURLRequest *, void (^)(id, NSError *)))gOrigAkAniReqComp)(self, _cmd, req, completion);
}

static id fuxi_ak_fetch_err(id self, SEL _cmd, BOOL prov, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(fetch-sync) -> Redwood OK");
        return d;
    }
    return ((id (*)(id, SEL, BOOL, NSError **))gOrigAkFetchErr)(self, _cmd, prov, err);
}

static void fuxi_ak_fetch_comp(id self, SEL _cmd, BOOL prov, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(fetch-async) -> Redwood OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkFetchComp)(self, _cmd, prov, completion);
}

static id fuxi_ak_priv_fetch_err(id self, SEL _cmd, BOOL prov, NSError **err) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AKAnisette(_fetch-sync) -> Redwood OK");
        return d;
    }
    return ((id (*)(id, SEL, BOOL, NSError **))gOrigAkPrivFetchErr)(self, _cmd, prov, err);
}

static void fuxi_ak_priv_fetch_comp(id self, SEL _cmd, BOOL prov, void (^completion)(id, NSError *)) {
    id d = fuxi_make_ak_anisette_data(NULL);
    if (d) {
        os_log(gLog, "FuxiAppleID: AKAnisette(_fetch-async) -> Redwood OK");
        if (completion) completion(d, nil);
        return;
    }
    ((void (*)(id, SEL, BOOL, void (^)(id, NSError *)))gOrigAkPrivFetchComp)(self, _cmd, prov, completion);
}

static void fuxi_patch_anisette_hdr_dict(NSMutableDictionary *m, NSDictionary *ani, NSURL *url);

static NSDictionary *fuxi_patch_ak_headers(NSDictionary *origHdrs, NSURL *url) {
    NSMutableDictionary *m = origHdrs ? [origHdrs mutableCopy] : [NSMutableDictionary dictionary];
    NSDictionary *ani = fuxi_fetch_anisette();
    int used = ani != nil ? 1 : 0;
    fuxi_patch_anisette_hdr_dict(m, ani, url);
    NSString *urlStr = url.absoluteString ?: @"";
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

static IMP gOrigAkUrlSessHdrs, gOrigAkUrlSessReqOrHdrs;
static BOOL gHookedAkUrlSessHdrs, gHookedAkUrlSessReqOrHdrs;

static void fuxi_patch_anisette_hdr_dict(NSMutableDictionary *m, NSDictionary *ani, NSURL *url) {
    NSString *host = url.host ?: @"";
    NSString *urlStr = url.absoluteString ?: @"";
    BOOL isGsa = [host hasSuffix:@"gsa.apple.com"] || [urlStr containsString:@"/grandslam/GsService2"];
    BOOL isSetup = [urlStr containsString:@"/setup/signin/v2/login"] ||
                   [urlStr containsString:@"/setup/prefpane/"] ||
                   [urlStr containsString:@"/setup/iosbuddy/"] ||
                   [urlStr containsString:@"/setup/authenticate"];
    fuxi_patch_gsa_header_dict(m, ani, isGsa, isSetup);
}

static NSURLRequest *fuxi_patch_anisette_urlreq(NSURLRequest *req, NSDictionary *ani) {
    if (!req) return req;
    NSMutableURLRequest *mreq = [req isKindOfClass:NSMutableURLRequest.class]
        ? (NSMutableURLRequest *)req : [req mutableCopy];
    NSMutableDictionary *m = mreq.allHTTPHeaderFields ? [mreq.allHTTPHeaderFields mutableCopy] : [NSMutableDictionary dictionary];
    fuxi_patch_anisette_hdr_dict(m, ani, mreq.URL);
    mreq.allHTTPHeaderFields = m;
    return mreq;
}

static void fuxi_ak_urlsess_hdrs(id self, SEL _cmd, NSURLSession *sess, NSURLSessionTask *task,
                                 NSURLResponse *resp, void (^completion)(BOOL, NSDictionary *)) {
    NSURL *url = task.currentRequest.URL ?: task.originalRequest.URL;
    void (^wrapped)(BOOL, NSDictionary *) = ^(BOOL ok, NSDictionary *hdrs) {
        NSMutableDictionary *m = hdrs ? [hdrs mutableCopy] : [NSMutableDictionary dictionary];
        NSString *baaErr = m[@"x-apple-baa-error"] ?: m[@"X-Apple-BAA-Error"] ?: @"";
        NSDictionary *ani = fuxi_fetch_anisette();
        fuxi_patch_anisette_hdr_dict(m, ani, url);
        NSArray *ks = [m.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSString *md = m[@"X-Apple-I-MD"];
        NSString *mdm = m[@"X-Apple-I-MD-M"];
        os_log_error(gLog, "FuxiAppleID: AKURLSessHdrs(clean) ok=%d strippedBaaErr=%{public}@ mdLen=%lu mdmLen=%lu rinfo=%{public}@ dev=%{public}@ url=%{public}@ keys=%{public}@",
               ok ? 1 : 0, baaErr, (unsigned long)md.length, (unsigned long)mdm.length,
               m[@"X-Apple-I-MD-RINFO"] ?: @"", m[@"X-Mme-Device-Id"] ?: @"",
               url.absoluteString ?: @"", [ks componentsJoinedByString:@","]);
        if (completion) completion(ok, m);
    };
    ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSURLResponse *, void (^)(BOOL, NSDictionary *)))gOrigAkUrlSessHdrs)(
        self, _cmd, sess, task, resp, wrapped);
}

static void fuxi_ak_urlsess_req_or_hdrs(id self, SEL _cmd, NSURLSession *sess, NSURLSessionTask *task,
                                        NSURLResponse *resp, void (^completion)(BOOL, id, id)) {
    NSURL *url = task.currentRequest.URL ?: task.originalRequest.URL;
    void (^wrapped)(BOOL, id, id) = ^(BOOL ok, id arg1, id arg2) {
        id out1 = arg1;
        id out2 = arg2;
        if (ok) {
            NSDictionary *ani = fuxi_fetch_anisette();
            if ([arg1 isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *m = [(NSDictionary *)arg1 mutableCopy];
                fuxi_patch_anisette_hdr_dict(m, ani, url);
                out1 = m;
            } else if ([arg1 isKindOfClass:NSURLRequest.class]) {
                out1 = fuxi_patch_anisette_urlreq((NSURLRequest *)arg1, ani);
            }
            if ([arg2 isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *m = [(NSDictionary *)arg2 mutableCopy];
                fuxi_patch_anisette_hdr_dict(m, ani, url);
                out2 = m;
            } else if ([arg2 isKindOfClass:NSURLRequest.class]) {
                out2 = fuxi_patch_anisette_urlreq((NSURLRequest *)arg2, ani);
            }
            NSDictionary *logDict = [out1 isKindOfClass:NSDictionary.class] ? (NSDictionary *)out1
                : ([out2 isKindOfClass:NSDictionary.class] ? (NSDictionary *)out2 : nil);
            os_log_error(gLog, "FuxiAppleID: AKURLSessReqOrHdrs(clean) ok=%d mdLen=%lu mdmLen=%lu rinfo=%{public}@ dev=%{public}@ url=%{public}@",
                   ok ? 1 : 0,
                   (unsigned long)[logDict[@"X-Apple-I-MD"] length],
                   (unsigned long)[logDict[@"X-Apple-I-MD-M"] length],
                   logDict[@"X-Apple-I-MD-RINFO"] ?: @"",
                   logDict[@"X-Mme-Device-Id"] ?: @"",
                   url.absoluteString ?: @"");
        }
        if (completion) completion(ok, out1, out2);
    };
    ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSURLResponse *, void (^)(BOOL, id, id)))gOrigAkUrlSessReqOrHdrs)(
        self, _cmd, sess, task, resp, wrapped);
}

// ============================================================================
// App Store / Media Services Mescal / FairPlay SAP signing
// Priority: on-device sapd (127.0.0.1:8099/sign) -> fuxi-anisetted (127.0.0.1:6969/mescal-sign) -> LAN relay
// ============================================================================
static IMP gOrigMescalPromise, gOrigMescalSync, gOrigMescalSessSign, gOrigMescalSessSignBag, gOrigMescalFpInit, gOrigMescalFpComplete, gOrigMescalFpSign;
static BOOL gHookedMescalPromise, gHookedMescalSync, gHookedMescalSessSign, gHookedMescalSessSignBag, gHookedMescalFpInit, gHookedMescalFpComplete, gHookedMescalFpSign;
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
static BOOL gHookedKbImport, gHookedKbImportLegacy;
static IMP gOrigKbImport, gOrigKbImportLegacy;
static BOOL gHookedAppDlMain, gHookedAppInstMain;
static IMP gOrigAppDlMain, gOrigAppInstMain;
static BOOL gHookedMiValidateSinf, gHookedMiFinalizeInstall;
static IMP gOrigMiValidateSinf, gOrigMiFinalizeInstall;
static void fuxi_sapd_log(NSString *msg);

static pthread_mutex_t gBuyCapMu = PTHREAD_MUTEX_INITIALIZER;
static NSString *gWinBuyURL = nil;
static NSMutableDictionary<NSString *, NSString *> *gWinBuyHdrs = nil;
static NSMutableDictionary<NSString *, NSString *> *gWinBuyCookies = nil;
static NSDictionary *gWinBuyBody = nil;
static NSMutableDictionary<NSNumber *, NSData *> *gSinfByItem = nil;
static NSMutableDictionary<NSString *, NSData *> *gSinfByBundle = nil;
static __thread int tInAppDlHook = 0;
static __thread int tInAppInstHook = 0;
static __thread int tInVariantBFetch = 0;

static void fuxi_merge_cookie_header_locked(NSMutableDictionary<NSString *, NSString *> *jar, NSString *cookieHdr) {
    if (!jar || !cookieHdr.length) return;
    NSArray<NSString *> *parts = [cookieHdr componentsSeparatedByString:@";"];
    for (NSString *part in parts) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange eq = [trimmed rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        NSString *name = [[trimmed substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *val = [[trimmed substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (name.length > 0 && name.length <= 128 && val.length <= 8192) {
            jar[name] = val;
        }
    }
}

static void fuxi_capture_response_cookies(id result) {
    const char *prog = getprogname();
    if (!prog || strcmp(prog, "appstored") != 0 || !result || tInVariantBFetch > 0) return;
    @try {
        id resp = [result respondsToSelector:sel_registerName("response")]
            ? ((id (*)(id, SEL))objc_msgSend)(result, sel_registerName("response")) : nil;
        if (![resp isKindOfClass:NSHTTPURLResponse.class]) return;
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
        NSURL *u = hr.URL;
        NSString *host = u.host.lowercaseString ?: @"";
        if (![host hasSuffix:@".apple.com"] && ![host isEqualToString:@"apple.com"]) return;
        NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookie cookiesWithResponseHeaderFields:hr.allHeaderFields forURL:u];
        if (cookies.count == 0) return;
        pthread_mutex_lock(&gBuyCapMu);
        if (!gWinBuyCookies) gWinBuyCookies = [NSMutableDictionary dictionaryWithCapacity:24];
        for (NSHTTPCookie *c in cookies) {
            if (c.name.length > 0 && c.value.length > 0) {
                gWinBuyCookies[c.name] = c.value;
            }
        }
        pthread_mutex_unlock(&gBuyCapMu);
    } @catch (NSException *ex) {}
}

static void fuxi_capture_buy_request(NSURLRequest *req) {
    const char *prog = getprogname();
    if (!prog || strcmp(prog, "appstored") != 0 || !req || tInVariantBFetch > 0) return;
    NSURL *reqURL = req.URL;
    NSString *host = reqURL.host.lowercaseString ?: @"";
    if (![host hasSuffix:@".apple.com"] && ![host isEqualToString:@"apple.com"]) return;
    NSDictionary<NSString *, NSString *> *hdrs = req.allHTTPHeaderFields;
    NSString *url = reqURL.absoluteString ?: @"";
    bool isBuy = [url containsString:@"/buyProduct"];

    NSDictionary *parsedBody = nil;
    if (isBuy) {
        NSData *body = req.HTTPBody;
        if (body.length > 0 && body.length <= 262144) {
            id pl = [NSPropertyListSerialization propertyListWithData:body options:0 format:NULL error:nil];
            if ([pl isKindOfClass:NSDictionary.class]) {
                parsedBody = (NSDictionary *)pl;
            }
        }
    }

    NSUInteger hCnt = 0, bCnt = 0, cCnt = 0;
    pthread_mutex_lock(&gBuyCapMu);
    if (!gWinBuyCookies) gWinBuyCookies = [NSMutableDictionary dictionaryWithCapacity:24];
    for (NSString *k in hdrs) {
        id vo = hdrs[k];
        if ([k isKindOfClass:NSString.class] && [vo isKindOfClass:NSString.class] &&
            [k caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) {
            fuxi_merge_cookie_header_locked(gWinBuyCookies, (NSString *)vo);
        }
    }
    if (isBuy) {
        if (!gWinBuyHdrs) gWinBuyHdrs = [NSMutableDictionary dictionaryWithCapacity:24];
        gWinBuyURL = [url copy];
        for (NSString *k in hdrs) {
            id vo = hdrs[k];
            if (![k isKindOfClass:NSString.class] || ![vo isKindOfClass:NSString.class]) continue;
            NSString *v = (NSString *)vo;
            if (!v.length) continue;
            NSString *existing = nil;
            for (NSString *ek in gWinBuyHdrs) {
                if ([ek caseInsensitiveCompare:k] == NSOrderedSame) { existing = ek; break; }
            }
            if (existing) [gWinBuyHdrs removeObjectForKey:existing];
            gWinBuyHdrs[k] = [v copy];
        }
        if (parsedBody.count > 0) gWinBuyBody = [parsedBody copy];
        hCnt = gWinBuyHdrs.count;
        bCnt = gWinBuyBody.count;
        cCnt = gWinBuyCookies.count;
    }
    pthread_mutex_unlock(&gBuyCapMu);

    if (isBuy) {
        static uint32_t sCapLog = 0;
        if (__atomic_fetch_add(&sCapLog, 1u, __ATOMIC_RELAXED) < 16u) {
            os_log_error(gLog, "FuxiStore: captured buyProduct url=%{public}@ hdrs=%lu bodyKeys=%lu cookies=%lu",
                         url, (unsigned long)hCnt, (unsigned long)bCnt, (unsigned long)cCnt);
        }
    }
}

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
    static uint32_t sLogCnt = 0;
    if (__atomic_fetch_add(&sLogCnt, 1u, __ATOMIC_RELAXED) < 40u) {
        os_log_error(gLog, "FuxiStore: %{public}@", msg);
    }
}

static NSDictionary *fuxi_anisetted_get_json(NSString *path) {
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

static NSDictionary *fuxi_fetch_anisetted_amd(void) {
    NSDictionary *d = fuxi_anisetted_get_json(@"/store");
    if (!d) return nil;
    NSString *otp = d[@"X-Apple-AMD"];
    NSString *mid = d[@"X-Apple-AMD-M"];
    if (![otp isKindOfClass:NSString.class] || otp.length == 0 ||
        ![mid isKindOfClass:NSString.class] || mid.length == 0) {
        return nil;
    }
    /* Stock iOS +[AMSAnisette _headersForRequest:account:type:] (type == 2) emits ONLY X-Apple-AMD and X-Apple-AMD-M. */
    return @{
        @"X-Apple-AMD": otp,
        @"X-Apple-AMD-M": mid,
    };
}

static id fuxi_ams_anisette_ihdrs(id self, SEL _cmd, id req, id account, long type) {
    if (type == 2L) {
        NSDictionary *amd = fuxi_fetch_anisetted_amd();
        if (amd) {
            fuxi_sapd_log([NSString stringWithFormat:@"AMD[%s] type=2 -> anisetted X-Apple-AMD(%lu) X-Apple-AMD-M(%lu)",
                           getprogname() ?: "?",
                           (unsigned long)[amd[@"X-Apple-AMD"] length],
                           (unsigned long)[amd[@"X-Apple-AMD-M"] length]]);
            return amd;
        }
        fuxi_sapd_log([NSString stringWithFormat:@"AMD[%s] type=2 -> anisetted NIL, fallback", getprogname() ?: "?"]);
    } else if (type == 1L) {
        uint64_t dsid = fuxi_extract_dsid(account);
        if (dsid != 0ULL && dsid != UINT64_MAX && dsid != UINT64_MAX - 1ULL) {
            NSDictionary *d = fuxi_anisetted_get_json([NSString stringWithFormat:@"/md?dsid=%llu", (unsigned long long)dsid]);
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
        NSDictionary *d = fuxi_anisetted_get_json([NSString stringWithFormat:@"/kbsync?dsid=%llu", (unsigned long long)dsid]);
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

static BOOL fuxi_kb_import_common(id data, NSError **error) {
    if ([data isKindOfClass:NSData.class] && [(NSData *)data length] > 0) {
        static uint32_t sKbImpLog = 0;
        if (__atomic_fetch_add(&sKbImpLog, 1u, __ATOMIC_RELAXED) < 8u) {
            fuxi_sapd_log([NSString stringWithFormat:@"KBIMPORT[%s] accepted (%lu B)",
                           getprogname() ?: "?", (unsigned long)[(NSData *)data length]]);
        }
        if (error) *error = nil;
        return YES;
    }
    if (error) {
        *error = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                                 userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay keybag unavailable" }];
    }
    return NO;
}
static BOOL fuxi_kb_import(id self, SEL _cmd, id data, NSError **error) {
    (void)self; (void)_cmd;
    return fuxi_kb_import_common(data, error);
}
static BOOL fuxi_kb_import_legacy(id self, SEL _cmd, id data, NSError **error) {
    (void)self; (void)_cmd;
    return fuxi_kb_import_common(data, error);
}

static BOOL fuxi_is_interesting_url(NSString *url) {
    if (!url.length) return NO;
    return [url containsString:@"auth.itunes"] || [url containsString:@"buy.itunes"] ||
           [url containsString:@"-buy.itunes"] || [url containsString:@"authenticate"] ||
           [url containsString:@"buyProduct"];
}

static id fuxi_ams_sess_data_task(id self, SEL _cmd, NSURLRequest *req) {
    @try {
        fuxi_capture_buy_request(req);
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

static int64_t fuxi_monotonic_ms(void);
static int64_t gSapdDeadUntilMs = 0;
static int64_t gMescalRelayDeadUntilMs = 0;
static uint32_t gMescalLogCnt = 0;

static bool fuxi_mescal_backend_ready(void) {
    int64_t nowMs = fuxi_monotonic_ms();
    if (nowMs < __atomic_load_n(&gMescalRelayDeadUntilMs, __ATOMIC_RELAXED) &&
        nowMs < __atomic_load_n(&gSapdDeadUntilMs, __ATOMIC_RELAXED)) {
        return false;
    }
    return true;
}

static NSData *fuxi_sapd_sign(NSData *payload) {
    if (!payload || payload.length == 0) return nil;
    int64_t nowMs = fuxi_monotonic_ms();
    int st1 = 0, err1 = 0, st2 = 0, err2 = 0, st3 = 0, err3 = 0;

    /* 1. Try local on-device fuxi-sapd (127.0.0.1:8099/sign). */
    if (nowMs >= __atomic_load_n(&gSapdDeadUntilMs, __ATOMIC_RELAXED)) {
        NSData *sig = fuxi_http_request_raw("127.0.0.1", 8099, "POST", "/sign", payload, 500, 25, &st1, &err1);
        if (st1 == 200 && sig.length > 0) {
            __atomic_store_n(&gSapdDeadUntilMs, 0LL, __ATOMIC_RELAXED);
            if (__atomic_fetch_add(&gMescalLogCnt, 1u, __ATOMIC_RELAXED) < 20u) {
                os_log_error(gLog, "FuxiMescal[%s]: signed %lu B -> %lu B (src=sapd)",
                             getprogname() ?: "?", (unsigned long)payload.length, (unsigned long)sig.length);
            }
            return sig;
        }
        __atomic_store_n(&gSapdDeadUntilMs, nowMs + 5000LL, __ATOMIC_RELAXED);
    }

    /* 2. Forward via unsandboxed on-device fuxi-anisetted (127.0.0.1:6969/mescal-sign -> sapd/relay). */
    if (nowMs < __atomic_load_n(&gMescalRelayDeadUntilMs, __ATOMIC_RELAXED)) {
        return nil;
    }
    NSData *sig = fuxi_http_request_raw("127.0.0.1", 6969, "POST", "/mescal-sign", payload, 2000, 25, &st2, &err2);
    if (st2 == 200 && sig.length > 0) {
        __atomic_store_n(&gMescalRelayDeadUntilMs, 0LL, __ATOMIC_RELAXED);
        if (__atomic_fetch_add(&gMescalLogCnt, 1u, __ATOMIC_RELAXED) < 20u) {
            os_log_error(gLog, "FuxiMescal[%s]: signed %lu B -> %lu B (src=anisetted)",
                         getprogname() ?: "?", (unsigned long)payload.length, (unsigned long)sig.length);
        }
        return sig;
    }
    if (st2 == 0 || st2 == 404) {
        char host[64] = {0};
        uint16_t port = 16969;
        fuxi_load_absinthe_relay(host, sizeof(host), &port);
        if (host[0] != '\0') {
            sig = fuxi_http_request_raw(host, port, "POST", "/mescal-sign", payload, 2500, 15, &st3, &err3);
            if (st3 == 200 && sig.length > 0) {
                __atomic_store_n(&gMescalRelayDeadUntilMs, 0LL, __ATOMIC_RELAXED);
                if (__atomic_fetch_add(&gMescalLogCnt, 1u, __ATOMIC_RELAXED) < 20u) {
                    os_log_error(gLog, "FuxiMescal[%s]: signed %lu B -> %lu B (src=direct-relay)",
                                 getprogname() ?: "?", (unsigned long)payload.length, (unsigned long)sig.length);
                }
                return sig;
            }
        }
    }
    __atomic_store_n(&gMescalRelayDeadUntilMs, nowMs + 5000LL, __ATOMIC_RELAXED);
    if (__atomic_fetch_add(&gMescalLogCnt, 1u, __ATOMIC_RELAXED) < 20u) {
        os_log_error(gLog, "FuxiMescal[%s]: sign failed (%lu B, sapd=%d/%d ani=%d/%d relay=%d/%d)",
                     getprogname() ?: "?", (unsigned long)payload.length,
                     st1, err1, st2, err2, st3, err3);
    }
    return nil;
}

static id fuxi_mescal_promise(id self, SEL _cmd, id data, NSInteger type, id bag) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    Class promiseCls = objc_getClass("AMSPromise");
    if (sig.length > 0 && promiseCls) {
        id promise = ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), sig);
        if (promise) return promise;
    }
    return ((id (*)(id, SEL, id, NSInteger, id))gOrigMescalPromise)(self, _cmd, data, type, bag);
}

static id fuxi_mescal_sync(id self, SEL _cmd, id data, NSInteger type, id bag, NSError **err) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    if (sig.length > 0) {
        if (err) *err = nil;
        return sig;
    }
    return gOrigMescalSync ? ((id (*)(id, SEL, id, NSInteger, id, NSError **))gOrigMescalSync)(self, _cmd, data, type, bag, err) : nil;
}

static id fuxi_mescal_sess_sign(id self, SEL _cmd, id data, id bag, NSError **err) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    if (sig.length > 0) {
        if (err) *err = nil;
        return sig;
    }
    return ((id (*)(id, SEL, id, id, NSError **))gOrigMescalSessSign)(self, _cmd, data, bag, err);
}

static IMP gOrigMescalFpExchange, gOrigMescalFpVerifySig, gOrigMescalFpVerifyPrime;
static BOOL gHookedMescalFpExchange, gHookedMescalFpVerifySig, gHookedMescalFpVerifyPrime;
static const void *kFuxiFpStubKey = &kFuxiFpStubKey;

typedef id (*FuxiFpInitFn)(__attribute__((ns_consumed)) id, SEL, NSInteger, id, NSError *__autoreleasing *) __attribute__((ns_returns_retained));
typedef id (*FuxiObjcAllocFn)(id, SEL) __attribute__((ns_returns_retained));

__attribute__((ns_returns_retained))
static id fuxi_mescal_fp_init(__attribute__((ns_consumed)) id self, SEL _cmd, NSInteger type, id logKey, NSError *__autoreleasing *err) {
    (void)self;
    (void)_cmd;
    (void)type;
    (void)logKey;
    if (!fuxi_mescal_backend_ready()) {
        if (err) {
            *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                                   userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay Mescal unavailable" }];
        }
        return nil;
    }
    if (err) *err = nil;
    Class cls = objc_getClass("AMSMescalFairPlay");
    if (!cls) return nil;
    id stub = ((FuxiObjcAllocFn)objc_msgSend)((id)cls, sel_registerName("alloc"));
    if (stub) {
        objc_setAssociatedObject(stub, kFuxiFpStubKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    return stub;
}

static id fuxi_mescal_fp_exchange(id self, SEL _cmd, id data, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFuxiFpStubKey) != nil) {
        if (err) {
            *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                                   userInfo:@{ NSLocalizedDescriptionKey: @"sapd loopback unavailable" }];
        }
        return nil;
    }
    return gOrigMescalFpExchange ? ((id (*)(id, SEL, id, NSError *__autoreleasing *))gOrigMescalFpExchange)(self, _cmd, data, err) : nil;
}

static BOOL fuxi_mescal_fp_complete(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

static BOOL fuxi_mescal_fp_verify_sig(id self, SEL _cmd, id sig, id data, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFuxiFpStubKey) != nil) {
        if (err) *err = nil;
        return YES;
    }
    return gOrigMescalFpVerifySig ? ((BOOL (*)(id, SEL, id, id, NSError *__autoreleasing *))gOrigMescalFpVerifySig)(self, _cmd, sig, data, err) : NO;
}

static BOOL fuxi_mescal_fp_verify_prime(id self, SEL _cmd, id sig, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFuxiFpStubKey) != nil) {
        if (err) *err = nil;
        return YES;
    }
    return gOrigMescalFpVerifyPrime ? ((BOOL (*)(id, SEL, id, NSError *__autoreleasing *))gOrigMescalFpVerifyPrime)(self, _cmd, sig, err) : NO;
}

static id fuxi_mescal_fp_sign(id self, SEL _cmd, id data, NSError *__autoreleasing *err) {
    NSData *sig = [data isKindOfClass:NSData.class] ? fuxi_sapd_sign((NSData *)data) : nil;
    if (sig.length > 0) {
        if (err) *err = nil;
        os_log(gLog, "FuxiAppleID: AMSMescalFairPlay signData(%lu) -> sapd %lu bytes",
               (unsigned long)[(NSData *)data length], (unsigned long)sig.length);
        return sig;
    }
    if (objc_getAssociatedObject(self, kFuxiFpStubKey) != nil) {
        if (err) {
            *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                                   userInfo:@{ NSLocalizedDescriptionKey: @"sapd loopback unavailable" }];
        }
        return nil;
    }
    return gOrigMescalFpSign ? ((id (*)(id, SEL, id, NSError *__autoreleasing *))gOrigMescalFpSign)(self, _cmd, data, err) : nil;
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
// 5. App Store Catalog / Storefront / Deadlock Guards (Redwood-aligned)
// ============================================================================
static NSString *fuxi_storefront(void) {
    static NSString *sStorefront = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/private/var/ngpu/storefront.txt",
            "/private/var/hakios_sapd/storefront.txt",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); ++i) {
            NSString *raw = [NSString stringWithContentsOfFile:@(paths[i]) encoding:NSUTF8StringEncoding error:nil];
            if (raw.length > 0) {
                NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (trimmed.length >= 6 && trimmed.length <= 32) {
                    sStorefront = trimmed;
                    break;
                }
            }
        }
        if (!sStorefront) {
            sStorefront = @"143465-19,29"; /* CN zh-Hans default */
        }
    });
    return sStorefront;
}

static bool fuxi_is_appstore_proc(void) {
    const char *p = getprogname();
    return p && !strcmp(p, "AppStore");
}

static bool fuxi_is_accountsd_proc(void) {
    const char *p = getprogname();
    return p && !strcmp(p, "accountsd");
}

static pthread_mutex_t gApiTokenMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gApiTokenCv = PTHREAD_COND_INITIALIZER;
static char gApiToken[1536] = "";

static int64_t fuxi_monotonic_ms(void) {
    struct timespec ts = {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static void fuxi_capture_api_token(NSData *data) {
    if (!data || data.length < 48 || data.length > 512u * 1024u) return;
    NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    const char *body = str.UTF8String;
    if (!body) return;
    char best[1536] = "";
    size_t bestLen = 0;
    for (const char *p = body; *p != '\0'; ++p) {
        if (*p == '"') {
            const char *end = strchr(p + 1, '"');
            if (!end) break;
            size_t len = (size_t)(end - p - 1);
            if (len > bestLen && len < sizeof(best)) {
                bestLen = len;
                memcpy(best, p + 1, len);
                best[len] = '\0';
            }
            p = end;
        }
    }
    if (bestLen > 40) {
        pthread_mutex_lock(&gApiTokenMu);
        bool changed = (strcmp(gApiToken, best) != 0);
        if (changed) {
            strlcpy(gApiToken, best, sizeof(gApiToken));
            pthread_cond_broadcast(&gApiTokenCv);
        }
        pthread_mutex_unlock(&gApiTokenMu);
        if (changed) {
            os_log_error(gLog, "FuxiAppleID: captured storefront apiToken (%zu chars)", bestLen);
        }
    }
}

static id fuxi_make_media_token(void) {
    Class tokCls = objc_getClass("AMSMediaToken");
    if (!tokCls) return nil;
    char buf[1536] = "";
    pthread_mutex_lock(&gApiTokenMu);
    strlcpy(buf, gApiToken, sizeof(buf));
    pthread_mutex_unlock(&gApiTokenMu);
    if (buf[0] == '\0') return nil; /* Never send a fake Bearer token -> HTTP 401 */
    NSString *tokStr = [NSString stringWithUTF8String:buf];
    if (!tokStr.length) return nil;
    NSDate *exp = [NSDate dateWithTimeIntervalSinceNow:36000.0];
    typedef id (*FuxiMediaTokInitFn)(__attribute__((ns_consumed)) id, SEL, id, id, double, BOOL) __attribute__((ns_returns_retained));
    id alloc = ((FuxiObjcAllocFn)objc_msgSend)((id)tokCls, sel_registerName("alloc"));
    if (!alloc) return nil;
    return ((FuxiMediaTokInitFn)objc_msgSend)(alloc, sel_registerName("initWithString:expirationDate:lifetime:valid:"),
                                              tokStr, exp, 36000.0, YES);
}

static IMP gOrigStorefront, gOrigStorefrontMedia, gOrigCachedStorefront;
static IMP gOrigBagSfFixed, gOrigBagSfActive, gOrigSharedFpDevType;
static IMP gOrigAcctForMedia, gOrigUpdateSf, gOrigAddCookies4;
static IMP gOrigMReqInitURL, gOrigMReqSetURL, gOrigSessCreate;
static IMP gOrigFetchMediaToken, gOrigResultData, gOrigShimBagValPriv;
static IMP gOrigReversePushEnabled, gOrigShouldEnableRP;
static BOOL gHookedStorefront, gHookedStorefrontMedia, gHookedCachedStorefront;
static BOOL gHookedBagSfFixed, gHookedBagSfActive, gHookedSharedFpDevType;
static BOOL gHookedAcctForMedia, gHookedUpdateSf, gHookedAddCookies4;
static BOOL gHookedMReqInitURL, gHookedMReqSetURL, gHookedSessCreate;
static BOOL gHookedFetchMediaToken, gHookedResultData, gHookedShimBagValPriv;
static BOOL gHookedRemoteSignDef, gHookedRemoteSignEnc;
static BOOL gHookedReversePushEnabled, gHookedShouldEnableRP;

static id fuxi_store_ams_storefront(id self, SEL _cmd) {
    id was = gOrigStorefront ? ((id (*)(id, SEL))gOrigStorefront)(self, _cmd) : nil;
    return was ?: fuxi_storefront();
}
static id fuxi_store_ams_storefront_media(id self, SEL _cmd, id mediaType) {
    id was = gOrigStorefrontMedia ? ((id (*)(id, SEL, id))gOrigStorefrontMedia)(self, _cmd, mediaType) : nil;
    return was ?: fuxi_storefront();
}
static id fuxi_store_cached_storefront(id self, SEL _cmd) {
    id was = gOrigCachedStorefront ? ((id (*)(id, SEL))gOrigCachedStorefront)(self, _cmd) : nil;
    return was ?: fuxi_storefront();
}
static id fuxi_store_bag_sf_fixed(id self, SEL _cmd, id mediaType) {
    id was = gOrigBagSfFixed ? ((id (*)(id, SEL, id))gOrigBagSfFixed)(self, _cmd, mediaType) : nil;
    return was ?: fuxi_storefront();
}
static id fuxi_store_bag_sf_active(id self, SEL _cmd, id mediaType) {
    id was = gOrigBagSfActive ? ((id (*)(id, SEL, id))gOrigBagSfActive)(self, _cmd, mediaType) : nil;
    return was ?: fuxi_storefront();
}
static id fuxi_store_shared_fp_devtype(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return fuxi_is_accountsd_proc() ? nil : @"FUXI-STORE-CLIENT";
}
static BOOL fuxi_store_no_remote_signing(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return NO;
}
static NSInteger fuxi_store_reverse_push_enabled(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 0;
}
static id fuxi_store_should_enable_rp(id self, SEL _cmd, id task) {
    Class promiseCls = objc_getClass("AMSPromise");
    Class boolCls = objc_getClass("AMSBoolean");
    if (promiseCls && boolCls) {
        id noObj = ((id (*)(id, SEL, BOOL))objc_msgSend)((id)boolCls, sel_registerName("booleanWithBool:"), NO);
        id p = noObj ? ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), noObj) : nil;
        if (p) return p;
    }
    return gOrigShouldEnableRP ? ((id (*)(id, SEL, id))gOrigShouldEnableRP)(self, _cmd, task) : nil;
}

static id fuxi_acct_continue_block(id self, SEL _cmd, id block) {
    (void)_cmd;
    if (block) {
        void (^cb)(id, id) = (void (^)(id, id))block;
        cb(self, nil);
    }
    Class promiseCls = objc_getClass("AMSPromise");
    return promiseCls ? ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), nil) : nil;
}

static void fuxi_teach_account_promise(void) {
    static int done = 0;
    if (__atomic_load_n(&done, __ATOMIC_ACQUIRE)) return;
    Class acctCls = objc_getClass("ACAccount");
    if (!acctCls) return;
    if (__atomic_exchange_n(&done, 1, __ATOMIC_ACQ_REL) != 0) return;
    if (!class_getInstanceMethod(acctCls, sel_registerName("continueWithBlock:"))) {
        class_addMethod(acctCls, sel_registerName("continueWithBlock:"), (IMP)fuxi_acct_continue_block, "@@:@?");
    }
    if (!class_getInstanceMethod(acctCls, sel_registerName("thenWithBlock:"))) {
        class_addMethod(acctCls, sel_registerName("thenWithBlock:"), (IMP)fuxi_acct_continue_block, "@@:@?");
    }
}

static id fuxi_store_acct_for_media(id self, SEL _cmd, id mediaType, BOOL updateSf) {
    fuxi_teach_account_promise();
    SEL localSel = sel_registerName("ams_localiTunesAccount");
    id local = [self respondsToSelector:localSel] ? ((id (*)(id, SEL))objc_msgSend)(self, localSel) : nil;
    Class promiseCls = objc_getClass("AMSPromise");
    if (local && promiseCls) {
        return ((id (*)(id, SEL, id))objc_msgSend)((id)promiseCls, sel_registerName("promiseWithResult:"), local);
    }
    return gOrigAcctForMedia ? ((id (*)(id, SEL, id, BOOL))gOrigAcctForMedia)(self, _cmd, mediaType, updateSf) : nil;
}

static id fuxi_store_update_sf(id self, SEL _cmd, id account) {
    Class bpCls = objc_getClass("AMSBinaryPromise");
    if (bpCls) {
        return ((id (*)(id, SEL))objc_msgSend)((id)bpCls, sel_registerName("promiseWithSuccess"));
    }
    return gOrigUpdateSf ? ((id (*)(id, SEL, id))gOrigUpdateSf)(self, _cmd, account) : nil;
}

static void fuxi_store_add_cookies4(id self, SEL _cmd, id account, id client, id bag, BOOL cleanup) {
    if (!account) return;
    SEL localSel = sel_registerName("ams_isLocalAccount");
    if ([account respondsToSelector:localSel] && ((BOOL (*)(id, SEL))objc_msgSend)(account, localSel)) {
        return;
    }
    if (gOrigAddCookies4) {
        ((void (*)(id, SEL, id, id, id, BOOL))gOrigAddCookies4)(self, _cmd, account, client, bag, cleanup);
    }
}

static void fuxi_apply_store_req_flags(id req, NSURL *url) {
    if (!req) return;
    SEL ssoSel = sel_registerName("set_preventsAppSSO:");
    if ([req respondsToSelector:ssoSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(req, ssoSel, YES);
    }
    NSString *host = url.host;
    if (host && ([host containsString:@"amp-api"] || [host containsString:@"mzstatic.com"] ||
                 [host isEqualToString:@"apps.apple.com"])) {
        SEL h3Sel = sel_registerName("setAssumesHTTP3Capable:");
        if ([req respondsToSelector:h3Sel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(req, h3Sel, NO);
        }
    }
}

typedef id (*FuxiMReqInitFn)(__attribute__((ns_consumed)) id, SEL, NSURL *, NSURLRequestCachePolicy, NSTimeInterval) __attribute__((ns_returns_retained));

__attribute__((ns_returns_retained))
static id fuxi_store_mreq_init_url(__attribute__((ns_consumed)) id self, SEL _cmd, NSURL *url,
                                   NSURLRequestCachePolicy policy, NSTimeInterval timeout) {
    id r = gOrigMReqInitURL ? ((FuxiMReqInitFn)gOrigMReqInitURL)(self, _cmd, url, policy, timeout) : nil;
    fuxi_apply_store_req_flags(r, url);
    return r;
}

static void fuxi_store_mreq_set_url(id self, SEL _cmd, NSURL *url) {
    if (gOrigMReqSetURL) {
        ((void (*)(id, SEL, NSURL *))gOrigMReqSetURL)(self, _cmd, url);
    }
    fuxi_apply_store_req_flags(self, url);
}

static void fuxi_store_sess_create(id self, SEL _cmd, id req, unsigned long long sp, id activity, id h1, id h2) {
    NSURL *u = [req respondsToSelector:@selector(URL)] ? ((NSURL *(*)(id, SEL))objc_msgSend)(req, @selector(URL)) : nil;
    NSString *us = u.absoluteString;
    bool wantApiTok = (us && [us containsString:@"apiToken"]);
    const char *prog = getprogname();
    bool isAppstored = (prog && strcmp(prog, "appstored") == 0);
    if (isAppstored && [req isKindOfClass:NSURLRequest.class]) {
        fuxi_capture_buy_request((NSURLRequest *)req);
    }
    bool wantRespCookies = (isAppstored && u.host.length > 0 &&
                            ([u.host.lowercaseString hasSuffix:@".apple.com"] ||
                             [u.host.lowercaseString isEqualToString:@"apple.com"]));
    if ((wantApiTok || wantRespCookies) && h2) {
        void (^origDone)(id, id) = [(void (^)(id, id))h2 copy];
        void (^wrapped)(id, id) = ^(id result, id error) {
            if (wantApiTok && result && [result respondsToSelector:sel_registerName("data")]) {
                NSData *d = ((NSData *(*)(id, SEL))objc_msgSend)(result, sel_registerName("data"));
                fuxi_capture_api_token(d);
            }
            if (wantRespCookies && result) {
                fuxi_capture_response_cookies(result);
            }
            origDone(result, error);
        };
        if (gOrigSessCreate) {
            ((void (*)(id, SEL, id, unsigned long long, id, id, id))gOrigSessCreate)(self, _cmd, req, sp, activity, h1, wrapped);
        }
        return;
    }
    if (gOrigSessCreate) {
        ((void (*)(id, SEL, id, unsigned long long, id, id, id))gOrigSessCreate)(self, _cmd, req, sp, activity, h1, h2);
    }
}

static id fuxi_store_fetch_media_token(id self, SEL _cmd) {
    if (!gOrigFetchMediaToken) return nil;
    if (!fuxi_is_appstore_proc()) {
        return ((id (*)(id, SEL))gOrigFetchMediaToken)(self, _cmd);
    }
    Class mutCls = objc_getClass("AMSMutablePromise");
    id ours = mutCls ? [[mutCls alloc] init] : nil;
    id real = ((id (*)(id, SEL))gOrigFetchMediaToken)(self, _cmd);
    if (!ours || !real || ![real respondsToSelector:sel_registerName("addFinishBlock:")]) {
        return real;
    }
    void (^finishBlock)(id, id) = ^(id result, id error) {
        SEL finSel = sel_registerName("isFinished");
        if ([ours respondsToSelector:finSel] && ((BOOL (*)(id, SEL))objc_msgSend)(ours, finSel)) return;
        if (result) {
            ((void (*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithResult:"), result);
        } else {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                if ([ours respondsToSelector:finSel] && ((BOOL (*)(id, SEL))objc_msgSend)(ours, finSel)) return;
                id made = fuxi_make_media_token();
                if (!([ours respondsToSelector:finSel] && ((BOOL (*)(id, SEL))objc_msgSend)(ours, finSel))) {
                    if (made) {
                        ((void (*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithResult:"), made);
                    } else if ([ours respondsToSelector:sel_registerName("finishWithError:")]) {
                        NSError *ferr = [error isKindOfClass:NSError.class]
                            ? (NSError *)error
                            : [NSError errorWithDomain:@"AMSErrorDomain" code:301
                                              userInfo:@{ NSLocalizedDescriptionKey: @"media token unavailable" }];
                        ((void (*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithError:"), ferr);
                    }
                }
            });
        }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(real, sel_registerName("addFinishBlock:"), finishBlock);
    return ours;
}

static int fuxi_fix_icons_walk(id obj, int depth) {
    if (!obj || depth >= 32) return 0;
    int changed = 0;
    if ([obj isKindOfClass:NSDictionary.class]) {
        static NSString *const iconKeys[4] = {
            @"iconArtwork", @"customIconArtwork", @"circularIconArtwork", @"ovalIconArtwork"
        };
        static NSString *const artKeys[4] = {
            @"artwork", @"customArtwork", @"circularArtwork", @"ovalArtwork"
        };
        NSDictionary *dict = (NSDictionary *)obj;
        for (int i = 0; i < 4; ++i) {
            id ia = dict[iconKeys[i]];
            id aw = dict[artKeys[i]];
            if ([ia isKindOfClass:NSMutableDictionary.class] && [aw isKindOfClass:NSDictionary.class]) {
                id iau = ((NSDictionary *)ia)[@"url"];
                id awu = ((NSDictionary *)aw)[@"url"];
                if ([iau isKindOfClass:NSString.class] && [awu isKindOfClass:NSString.class] &&
                    [(NSString *)iau containsString:@"Placeholder.mill"] &&
                    ![(NSString *)awu containsString:@"Placeholder.mill"]) {
                    ((NSMutableDictionary *)ia)[@"url"] = awu;
                    changed++;
                }
            }
        }
        for (id val in dict.allValues) {
            changed += fuxi_fix_icons_walk(val, depth + 1);
        }
    } else if ([obj isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)obj) {
            changed += fuxi_fix_icons_walk(item, depth + 1);
        }
    }
    return changed;
}

static id fuxi_store_result_data(id self, SEL _cmd) {
    if (!gOrigResultData) return nil;
    id raw = ((id (*)(id, SEL))gOrigResultData)(self, _cmd);
    if (!fuxi_is_appstore_proc() || ![raw isKindOfClass:NSData.class]) return raw;
    NSData *data = (NSData *)raw;
    static char kIconCacheKey;
    id cached = objc_getAssociatedObject(self, &kIconCacheKey);
    if (cached) return (cached == NSNull.null) ? data : cached;
    id resp = [self respondsToSelector:@selector(response)] ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(response)) : nil;
    NSURL *u = [resp respondsToSelector:@selector(URL)] ? ((NSURL *(*)(id, SEL))objc_msgSend)(resp, @selector(URL)) : nil;
    NSString *us = u.absoluteString;
    NSData *patched = nil;
    if (us && [us containsString:@"amp-api"] &&
        data.length >= 16u && data.length <= 4u * 1024u * 1024u &&
        memmem(data.bytes, data.length, "Placeholder.mill", 16u) != NULL) {
        NSError *err = nil;
        id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&err];
        if (root && fuxi_fix_icons_walk(root, 0) > 0) {
            patched = [NSJSONSerialization dataWithJSONObject:root options:0 error:&err];
        }
    }
    objc_setAssociatedObject(self, &kIconCacheKey, patched ? (id)patched : NSNull.null, OBJC_ASSOCIATION_RETAIN);
    return patched ?: data;
}

static id fuxi_bag_value_for_key_priv(id self, SEL _cmd, id key, NSUInteger valueType) {
    id r = gOrigShimBagValPriv ? ((id (*)(id, SEL, id, NSUInteger))gOrigShimBagValPriv)(self, _cmd, key, valueType) : nil;
    if (valueType == 0 && [key isKindOfClass:NSString.class] && [key isEqualToString:@"absinthe-requests"] && fuxi_bag_missing(r)) {
        id frozen = fuxi_frozen_bag_value(key, valueType);
        if (frozen) return frozen;
    }
    return r;
}

// ============================================================================
// 5B. FairPlay Daemon / XPC / Subscription Fast-Fail Guards (Redwood-aligned)
// ============================================================================
static BOOL gHookedFpCtxId, gHookedKbFpCtx, gHookedKbFpCtxSwift, gHookedKbImportDiv;
static BOOL gHookedSsFpDevType, gHookedSsvSubEnum, gHookedSsvSubStatus, gHookedSsvSubStop;
static BOOL gHookedSsvSubImp1, gHookedSsvSubImp2, gHookedSsvSubGenBag, gHookedSsvSapInit;
static BOOL gHookedFpXpcInitMach;
static IMP gOrigFpXpcInitMach;

static uint32_t fuxi_ams_fp_ctx_id(id self, SEL _cmd, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd;
    if (err) {
        *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay context unavailable" }];
    }
    return 0u;
}
static id fuxi_kb_fp_ctx(id self, SEL _cmd, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd;
    if (err) {
        *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay keybag unavailable" }];
    }
    return nil;
}
static BOOL fuxi_kb_import_div(id self, SEL _cmd, id data, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd; (void)data;
    if (err) {
        *err = [NSError errorWithDomain:@"AMSErrorDomain" code:204
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay diversity bag unavailable" }];
    }
    return NO;
}
static id fuxi_ss_fp_devtype(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return fuxi_is_accountsd_proc() ? nil : @"FUXI-STORE-CLIENT";
}
static void fuxi_ssv_sub_enum(id self, SEL _cmd, id block) {
    (void)self; (void)_cmd; (void)block;
}
static id fuxi_ssv_sub_status(id self, SEL _cmd, unsigned long long uid) {
    (void)self; (void)_cmd; (void)uid;
    return nil;
}
static BOOL fuxi_ssv_sub_stop(id self, SEL _cmd, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd;
    if (err) {
        *err = [NSError errorWithDomain:@"SSVFairPlayErrorDomain" code:-1
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay unavailable" }];
    }
    return NO;
}
static BOOL fuxi_ssv_sub_imp1(id self, SEL _cmd, id data, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd; (void)data;
    if (err) {
        *err = [NSError errorWithDomain:@"SSVFairPlayErrorDomain" code:-1
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay unavailable" }];
    }
    return NO;
}
static BOOL fuxi_ssv_sub_imp2(id self, SEL _cmd, id data, id lease, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd; (void)data; (void)lease;
    if (err) {
        *err = [NSError errorWithDomain:@"SSVFairPlayErrorDomain" code:-1
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay unavailable" }];
    }
    return NO;
}
static BOOL fuxi_ssv_sub_genbag(id self, SEL _cmd, unsigned long long uid, unsigned int tx,
                                id mid, NSData *__autoreleasing *outBag, NSError *__autoreleasing *err) {
    (void)self; (void)_cmd; (void)uid; (void)tx; (void)mid;
    if (outBag) *outBag = nil;
    if (err) {
        *err = [NSError errorWithDomain:@"SSVFairPlayErrorDomain" code:-1
                               userInfo:@{ NSLocalizedDescriptionKey: @"FairPlay unavailable" }];
    }
    return NO;
}
__attribute__((ns_returns_retained))
static id fuxi_ssv_sap_ctx_init(__attribute__((ns_consumed)) id self, SEL _cmd, NSInteger version) {
    (void)self; (void)_cmd; (void)version;
    return nil;
}
typedef id (*FuxiXpcInitMachFn)(__attribute__((ns_consumed)) id, SEL, id, NSUInteger) __attribute__((ns_returns_retained));
typedef id (*FuxiXpcInitEpFn)(__attribute__((ns_consumed)) id, SEL, id) __attribute__((ns_returns_retained));
__attribute__((ns_returns_retained))
static id fuxi_fp_xpc_init_mach(__attribute__((ns_consumed)) id self, SEL _cmd, id serviceName, NSUInteger options) {
    const char *svc = [serviceName isKindOfClass:NSString.class] ? [(NSString *)serviceName UTF8String] : NULL;
    if (svc && (strstr(svc, "fairplayd") != NULL || strstr(svc, "FairPlay") != NULL)) {
        Class listenerCls = objc_getClass("NSXPCListener");
        SEL sAnon = sel_registerName("anonymousListener");
        SEL sEp = sel_registerName("endpoint");
        SEL sInitEp = sel_registerName("initWithListenerEndpoint:");
        SEL sInv = sel_registerName("invalidate");
        if (listenerCls && [(id)listenerCls respondsToSelector:sAnon] && [self respondsToSelector:sInitEp]) {
            id listener = ((id (*)(id, SEL))objc_msgSend)((id)listenerCls, sAnon);
            id ep = (listener && [listener respondsToSelector:sEp])
                ? ((id (*)(id, SEL))objc_msgSend)(listener, sEp) : nil;
            if (ep) {
                id conn = ((FuxiXpcInitEpFn)objc_msgSend)(self, sInitEp, ep);
                if ([listener respondsToSelector:sInv]) ((void (*)(id, SEL))objc_msgSend)(listener, sInv);
                if (conn && [conn respondsToSelector:sInv]) ((void (*)(id, SEL))objc_msgSend)(conn, sInv);
                return conn;
            }
            if (listener && [listener respondsToSelector:sInv]) ((void (*)(id, SEL))objc_msgSend)(listener, sInv);
        }
    }
    return gOrigFpXpcInitMach ? ((FuxiXpcInitMachFn)gOrigFpXpcInitMach)(self, _cmd, serviceName, options) : nil;
}

// ============================================================================
// Helper + Hook installer
// ============================================================================
static void fuxi_swizzle_any(Class cls, const char *selName, IMP replacement, IMP *origOut, BOOL *flag, const char *label) {
    if (!cls || *flag) return;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP cur = method_getImplementation(m);
    if (cur == replacement) {
        *flag = YES;
        return;
    }
    if (origOut) *origOut = cur;
    Class sup = class_getSuperclass(cls);
    if (sup && m == class_getInstanceMethod(sup, sel)) {
        if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) return;
    } else {
        method_setImplementation(m, replacement);
    }
    *flag = YES;
    os_log(gLog, "FuxiAppleID: hooked %{public}s", label);
}

static void fuxi_swizzle_class(Class cls, const char *selName, IMP replacement, IMP *origOut, BOOL *flag, const char *label) {
    if (!cls || *flag) return;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return;
    Class meta = object_getClass((id)cls);
    if (!meta) return;
    IMP cur = method_getImplementation(m);
    if (cur == replacement) {
        *flag = YES;
        return;
    }
    if (origOut) *origOut = cur;
    Class supMeta = class_getSuperclass(meta);
    if (supMeta && m == class_getInstanceMethod(supMeta, sel)) {
        if (!class_addMethod(meta, sel, replacement, method_getTypeEncoding(m))) return;
    } else {
        method_setImplementation(m, replacement);
    }
    *flag = YES;
    os_log(gLog, "FuxiAppleID: hooked %{public}s", label);
}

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

static Class fuxi_find_class_suffix(const char *exactName) {
    if (!exactName || !exactName[0]) return Nil;
    Class cls = objc_getClass(exactName);
    if (cls) return cls;
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    if (!list) return Nil;
    size_t wantLen = strlen(exactName);
    Class found = Nil;
    for (unsigned int i = 0; i < count; ++i) {
        const char *nm = class_getName(list[i]);
        if (!nm) continue;
        size_t nl = strlen(nm);
        if (nl >= wantLen && strcmp(nm + nl - wantLen, exactName) == 0) {
            found = list[i];
            break;
        }
    }
    free(list);
    return found;
}

static void fuxi_app_install_dl_main(id self, SEL _cmd, id handler);
static void fuxi_app_install_dl_main0(id self, SEL _cmd);
static void fuxi_app_install_inst_main(id self, SEL _cmd);
static BOOL fuxi_mi_validate_sinf(id self, SEL _cmd, NSError *__autoreleasing *err);
static BOOL fuxi_mi_finalize_install(id self, SEL _cmd, NSError *__autoreleasing *err);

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
            fuxi_swizzle_any(shim, "_bagValueForKey:valueType:", (IMP)fuxi_bag_value_for_key_priv, &gOrigShimBagValPriv, &gHookedShimBagValPriv, "-[ISAMSBagShim _bagValueForKey:valueType:]");
        }
    }

    if (gRoles & kRoleFairPlayUA) {
        Class ua = objc_getClass("AMSUserAgent");
        fuxi_swizzle(ua, "_iOSComponentFairPlayDeviceType", (IMP)fuxi_fp_device_type, NULL, &gHookedFpUA, "-[AMSUserAgent _iOSComponentFairPlayDeviceType]");
        fuxi_swizzle_any(ua, "_sharedComponentFairPlayDeviceType", (IMP)fuxi_store_shared_fp_devtype, &gOrigSharedFpDevType, &gHookedSharedFpDevType, "-[AMSUserAgent _sharedComponentFairPlayDeviceType]");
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
        Class aaCtx = objc_getClass("AAURLSessionContext");
        fuxi_swizzle(aaCtx, "URLSession:task:getAppleIDHeadersForResponse:completionHandler:", (IMP)fuxi_aa_ctx_appleid_hdrs, &gOrigAaCtxAppleIdHdrs, &gHookedAaCtxAppleIdHdrs, "-[AAURLSessionContext URLSession:task:getAppleIDHeadersForResponse:completionHandler:]");
        fuxi_swizzle(aaCtx, "_additionalAbsintheHeadersForData:withFlowID:completion:", (IMP)fuxi_aa_ctx_absinthe_hdrs, &gOrigAaCtxAbsintheHdrs, &gHookedAaCtxAbsintheHdrs, "-[AAURLSessionContext _additionalAbsintheHeadersForData:withFlowID:completion:]");
        Class mutReq = objc_getClass("NSMutableURLRequest");
        fuxi_swizzle(mutReq, "aa_addDeviceIDHeader", (IMP)fuxi_aa_add_devid_hdr, &gOrigAaAddDevId, &gHookedAaAddDevId, "-[NSMutableURLRequest aa_addDeviceIDHeader]");
    }

    if (gRoles & (kRoleAbsinthe | kRoleAnisette)) {
        Class nsSess = objc_getClass("NSURLSession");
        fuxi_swizzle(nsSess, "dataTaskWithRequest:", (IMP)fuxi_ns_data_task, &gOrigNsDataTask, &gHookedNsDataTask, "-[NSURLSession dataTaskWithRequest:]");
        fuxi_swizzle(nsSess, "dataTaskWithRequest:completionHandler:", (IMP)fuxi_ns_data_task_comp, &gOrigNsDataTaskComp, &gHookedNsDataTaskComp, "-[NSURLSession dataTaskWithRequest:completionHandler:]");
        Class nsLocal = objc_getClass("__NSURLSessionLocal");
        fuxi_swizzle(nsLocal, "dataTaskWithRequest:", (IMP)fuxi_ns_local_data_task, &gOrigNsLocalDataTask, &gHookedNsLocalDataTask, "-[__NSURLSessionLocal dataTaskWithRequest:]");
        fuxi_swizzle(nsLocal, "dataTaskWithRequest:completionHandler:", (IMP)fuxi_ns_local_data_task_comp, &gOrigNsLocalDataTaskComp, &gHookedNsLocalDataTaskComp, "-[__NSURLSessionLocal dataTaskWithRequest:completionHandler:]");
    }

    if (gRoles & kRoleAnisette) {
        Class akSess = objc_getClass("AKAppleIDSession");
        fuxi_swizzle(akSess, "URLSession:task:getAppleIDHeadersForResponse:completionHandler:", (IMP)fuxi_ak_urlsess_hdrs, &gOrigAkUrlSessHdrs, &gHookedAkUrlSessHdrs, "-[AKAppleIDSession URLSession:task:getAppleIDHeadersForResponse:completionHandler:]");
        fuxi_swizzle(akSess, "URLSession:task:getAppleIDRequestOrHeadersForResponse:completionHandler:", (IMP)fuxi_ak_urlsess_req_or_hdrs, &gOrigAkUrlSessReqOrHdrs, &gHookedAkUrlSessReqOrHdrs, "-[AKAppleIDSession URLSession:task:getAppleIDRequestOrHeadersForResponse:completionHandler:]");

        /* Inside akd, every system-wide Anisette lookup converges on AKNativeAnisetteService.
         * Without SEP, ADIGetIDMSRouting fails with -45059 and triggers 60s provisioning timeouts.
         * Serve real ADI tickets directly from on-device fuxi-anisetted (127.0.0.1:6969). */
        Class nativeAni = objc_getClass("AKNativeAnisetteService");
        if (nativeAni) {
            fuxi_swizzle(nativeAni, "_tq_anisetteDataWithRoutingInfoForLastKnownDSIDWithError:", (IMP)fuxi_ak_native_rinfo, &gOrigAkNativeRinfo, &gHookedAkNativeRinfo, "-[AKNativeAnisetteService _tq_anisetteDataWithRoutingInfoForLastKnownDSIDWithError:]");
            fuxi_swizzle(nativeAni, "_tq_anisetteDataForDSID:withError:", (IMP)fuxi_ak_native_dsid, &gOrigAkNativeDsid, &gHookedAkNativeDsid, "-[AKNativeAnisetteService _tq_anisetteDataForDSID:withError:]");
            fuxi_swizzle(nativeAni, "_shouldAddBAAV1HeadersWithCompletion:", (IMP)fuxi_ak_native_should_baa, &gOrigAkNativeBaa, &gHookedAkNativeBaa, "-[AKNativeAnisetteService _shouldAddBAAV1HeadersWithCompletion:]");
            fuxi_swizzle(nativeAni, "_isProcessExemptedFromVMBAA", (IMP)fuxi_ak_native_vm_baa_exempt, &gOrigAkNativeVmExempt, &gHookedAkNativeVmExempt, "-[AKNativeAnisetteService _isProcessExemptedFromVMBAA]");
            fuxi_swizzle(nativeAni, "fetchAnisetteDataAndProvisionIfNecessary:withCompletion:", (IMP)fuxi_ak_nat_fetch, &gOrigAkNatFetch, &gHookedAkNatFetch, "-[AKNativeAnisetteService fetchAnisetteDataAndProvisionIfNecessary:withCompletion:]");
            fuxi_swizzle(nativeAni, "provisionAnisetteWithCompletion:", (IMP)fuxi_ak_nat_prov, &gOrigAkNatProv, &gHookedAkNatProv, "-[AKNativeAnisetteService provisionAnisetteWithCompletion:]");
            fuxi_swizzle(nativeAni, "syncAnisetteWithSIMData:completion:", (IMP)fuxi_ak_nat_sync, &gOrigAkNatSync, &gHookedAkNatSync, "-[AKNativeAnisetteService syncAnisetteWithSIMData:completion:]");
            fuxi_swizzle(nativeAni, "eraseAnisetteWithCompletion:", (IMP)fuxi_ak_nat_erase, &gOrigAkNatErase, &gHookedAkNatErase, "-[AKNativeAnisetteService eraseAnisetteWithCompletion:]");
            fuxi_swizzle(nativeAni, "legacyAnisetteDataForDSID:withCompletion:", (IMP)fuxi_ak_nat_legacy, &gOrigAkNatLegacy, &gHookedAkNatLegacy, "-[AKNativeAnisetteService legacyAnisetteDataForDSID:withCompletion:]");
            fuxi_swizzle(nativeAni, "fetchAttestationDataForRequestData:completion:", (IMP)fuxi_ak_nat_att_req, &gOrigAkNatAttReq, &gHookedAkNatAttReq, "-[AKNativeAnisetteService fetchAttestationDataForRequestData:completion:]");
        }

        Class akDev = objc_getClass("AKDevice");
        if (akDev) {
            fuxi_swizzle(akDev, "isStrongDeviceIdentitySupported", (IMP)fuxi_ak_device_strong_id, &gOrigAkDevStrongId, &gHookedAkDevStrongId, "-[AKDevice isStrongDeviceIdentitySupported]");
        }
        Class akStrong = objc_getClass("AKStrongDeviceIdentitySigner");
        if (akStrong) {
            fuxi_swizzle(akStrong, "_shouldExcludeBAAForProcess:host:completion:", (IMP)fuxi_ak_should_exclude_baa, &gOrigAkShouldExclBaa, &gHookedAkShouldExclBaa, "-[AKStrongDeviceIdentitySigner _shouldExcludeBAAForProcess:host:completion:]");
        }
        Class akBaa = objc_getClass("AKBAAAttestationData");
        if (akBaa) {
            fuxi_swizzle(akBaa, "updateFromAnisetteData:", (IMP)fuxi_ak_baa_update, &gOrigAkBaaUpdate, &gHookedAkBaaUpdate, "-[AKBAAAttestationData updateFromAnisetteData:]");
            fuxi_swizzle(akBaa, "allHeaders", (IMP)fuxi_ak_baa_all_hdrs, &gOrigAkBaaAllHdrs, &gHookedAkBaaAllHdrs, "-[AKBAAAttestationData allHeaders]");
        }
        const char *aniProg = getprogname();
        if (aniProg && !strcmp(aniProg, "akd")) {
            Class aias = objc_getClass("AIASSession");
            if (aias) {
                fuxi_swizzle(aias, "requestWithURL:data:clientInfo:proxiedClientInfo:companionClientInfo:teamId:clientId:additionalHeaders:", (IMP)fuxi_aias_request_with_url, &gOrigAiasReqWithUrl, &gHookedAiasReqWithUrl, "-[AIASSession requestWithURL:data:clientInfo:...]");
            }
        }

        /* Also hook client-side AKAnisetteProvisioningController selectors (V57AP iOS 27 DSC verified)
         * so Preferences/appleaccountd/accountsd/amsaccountsd never stall on com.apple.ak.anisette.xpc. */
        Class ani = objc_getClass("AKAnisetteProvisioningController");
        if (ani) {
            struct { const char *sel; IMP imp; IMP *orig; BOOL *flag; } kAni[] = {
                { "anisetteDataWithError:", (IMP)fuxi_ak_ani_err, &gOrigAkAniErr, &gHookedAkAniErr },
                { "anisetteDataWithCompletion:", (IMP)fuxi_ak_ani_comp, &gOrigAkAniComp, &gHookedAkAniComp },
                { "anisetteDataForURLRequest:error:", (IMP)fuxi_ak_ani_req_err, &gOrigAkAniReqErr, &gHookedAkAniReqErr },
                { "anisetteDataForURLRequest:completion:", (IMP)fuxi_ak_ani_req_comp, &gOrigAkAniReqComp, &gHookedAkAniReqComp },
                { "fetchAnisetteDataAndProvisionIfNecessary:error:", (IMP)fuxi_ak_fetch_err, &gOrigAkFetchErr, &gHookedAkFetchErr },
                { "fetchAnisetteDataAndProvisionIfNecessary:withCompletion:", (IMP)fuxi_ak_fetch_comp, &gOrigAkFetchComp, &gHookedAkFetchComp },
                { "_fetchAnisetteDataAndProvisionIfNecessary:error:", (IMP)fuxi_ak_priv_fetch_err, &gOrigAkPrivFetchErr, &gHookedAkPrivFetchErr },
                { "_fetchAnisetteDataAndProvisionIfNecessary:withCompletion:", (IMP)fuxi_ak_priv_fetch_comp, &gOrigAkPrivFetchComp, &gHookedAkPrivFetchComp },
            };
            for (size_t i = 0; i < sizeof(kAni) / sizeof(kAni[0]); ++i) {
                fuxi_swizzle(ani, kAni[i].sel, kAni[i].imp, kAni[i].orig, kAni[i].flag, kAni[i].sel);
            }
        }

        Class devProv = objc_getClass("AADeviceProvisioningSession");
        if (devProv) {
            fuxi_swizzle(devProv, "addDeviceProvisioningData:sendEmpty:", (IMP)fuxi_aa_dev_prov_add, &gOrigAaDevProvAdd, &gHookedAaDevProvAdd, "-[AADeviceProvisioningSession addDeviceProvisioningData:sendEmpty:]");
        }
    }

    if (gRoles & kRoleMescal) {
        Class mescal = objc_getClass("AMSMescal");
        if (mescal) {
            Class meta = object_getClass(mescal);
            fuxi_swizzle(meta, "signaturePromiseFromData:type:bag:", (IMP)fuxi_mescal_promise, &gOrigMescalPromise, &gHookedMescalPromise, "+[AMSMescal signaturePromiseFromData:type:bag:]");
            fuxi_swizzle(meta, "signatureFromData:type:bag:error:", (IMP)fuxi_mescal_sync, &gOrigMescalSync, &gHookedMescalSync, "+[AMSMescal signatureFromData:type:bag:error:]");
        }
        Class msess = objc_getClass("AMSMescalSession");
        fuxi_swizzle(msess, "signData:bag:error:", (IMP)fuxi_mescal_sess_sign, &gOrigMescalSessSign, &gHookedMescalSessSign, "-[AMSMescalSession signData:bag:error:]");
        fuxi_swizzle(msess, "signData:bag:", (IMP)fuxi_mescal_sess_sign_bag, &gOrigMescalSessSignBag, &gHookedMescalSessSignBag, "-[AMSMescalSession signData:bag:]");
        Class mfp = objc_getClass("AMSMescalFairPlay");
        fuxi_swizzle(mfp, "initWithMescalType:logKey:error:", (IMP)fuxi_mescal_fp_init, &gOrigMescalFpInit, &gHookedMescalFpInit, "-[AMSMescalFairPlay initWithMescalType:logKey:error:]");
        fuxi_swizzle_any(mfp, "exchangeData:error:", (IMP)fuxi_mescal_fp_exchange, &gOrigMescalFpExchange, &gHookedMescalFpExchange, "-[AMSMescalFairPlay exchangeData:error:]");
        fuxi_swizzle(mfp, "isComplete", (IMP)fuxi_mescal_fp_complete, &gOrigMescalFpComplete, &gHookedMescalFpComplete, "-[AMSMescalFairPlay isComplete]");
        fuxi_swizzle(mfp, "signData:error:", (IMP)fuxi_mescal_fp_sign, &gOrigMescalFpSign, &gHookedMescalFpSign, "-[AMSMescalFairPlay signData:error:]");
        fuxi_swizzle_any(mfp, "verifySignature:forData:error:", (IMP)fuxi_mescal_fp_verify_sig, &gOrigMescalFpVerifySig, &gHookedMescalFpVerifySig, "-[AMSMescalFairPlay verifySignature:forData:error:]");
        fuxi_swizzle_any(mfp, "verifyPrimeSignature:error:", (IMP)fuxi_mescal_fp_verify_prime, &gOrigMescalFpVerifyPrime, &gHookedMescalFpVerifyPrime, "-[AMSMescalFairPlay verifyPrimeSignature:error:]");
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
            fuxi_swizzle_any(amsKb, "importKeybagWithData:error:", (IMP)fuxi_kb_import, &gOrigKbImport, &gHookedKbImport, "-[AMSKeybag importKeybagWithData:error:]");
            fuxi_swizzle_any(amsKb, "importKeybagData:outError:", (IMP)fuxi_kb_import_legacy, &gOrigKbImportLegacy, &gHookedKbImportLegacy, "-[AMSKeybag importKeybagData:outError:]");
        }
        const char *prog = getprogname();
        if (prog && !strcmp(prog, "appstored")) {
            Class dlTask = fuxi_find_class_suffix("AppInstallDownloadTask");
            if (dlTask && !gHookedAppDlMain) {
                if (class_getInstanceMethod(dlTask, sel_registerName("mainWithCompletionHandler:"))) {
                    fuxi_swizzle_any(dlTask, "mainWithCompletionHandler:", (IMP)fuxi_app_install_dl_main, &gOrigAppDlMain, &gHookedAppDlMain, "-[AppInstallDownloadTask mainWithCompletionHandler:]");
                } else if (class_getInstanceMethod(dlTask, sel_registerName("main"))) {
                    fuxi_swizzle_any(dlTask, "main", (IMP)fuxi_app_install_dl_main0, &gOrigAppDlMain, &gHookedAppDlMain, "-[AppInstallDownloadTask main]");
                }
                if (gHookedAppDlMain) {
                    os_log_error(gLog, "FuxiStore: armed AppInstallDownloadTask (class=%{public}s)", class_getName(dlTask));
                }
            }
            Class instTask = fuxi_find_class_suffix("AppInstallInstallTask");
            if (instTask && !gHookedAppInstMain) {
                fuxi_swizzle_any(instTask, "main", (IMP)fuxi_app_install_inst_main, &gOrigAppInstMain, &gHookedAppInstMain, "-[AppInstallInstallTask main]");
                if (gHookedAppInstMain) {
                    os_log_error(gLog, "FuxiStore: armed AppInstallInstallTask (class=%{public}s)", class_getName(instTask));
                }
            }
        }
        if (prog && !strcmp(prog, "accountsd")) {
            Class nsSess = objc_getClass("NSURLSession");
            fuxi_swizzle(nsSess, "dataTaskWithRequest:", (IMP)fuxi_ns_sess_data_task_auth, &gOrigNsSessDataTaskAuth, &gHookedNsSessDataTaskAuth, "-[NSURLSession dataTaskWithRequest:] (auth_native->fast)");
        }
    }

    if (gRoles & kRoleStoreCatalog) {
        Class amsDef = objc_getClass("AMSDefaults");
        fuxi_swizzle_class(amsDef, "enableRemoteSecuritySigning", (IMP)fuxi_store_no_remote_signing, NULL, &gHookedRemoteSignDef, "+[AMSDefaults enableRemoteSecuritySigning]");
        fuxi_swizzle_class(amsDef, "reversePushEnabled", (IMP)fuxi_store_reverse_push_enabled, &gOrigReversePushEnabled, &gHookedReversePushEnabled, "+[AMSDefaults reversePushEnabled]");
        Class reqEnc = objc_getClass("AMSURLRequestEncoder");
        fuxi_swizzle_any(reqEnc, "enableRemoteSecuritySigning", (IMP)fuxi_store_no_remote_signing, NULL, &gHookedRemoteSignEnc, "-[AMSURLRequestEncoder enableRemoteSecuritySigning]");
        Class protoH = objc_getClass("AMSURLProtocolHandler");
        fuxi_swizzle_any(protoH, "shouldEnableReversePushForTask:", (IMP)fuxi_store_should_enable_rp, &gOrigShouldEnableRP, &gHookedShouldEnableRP, "-[AMSURLProtocolHandler shouldEnableReversePushForTask:]");

        if (!fuxi_is_accountsd_proc()) {
            Class mutReq = objc_getClass("NSMutableURLRequest");
            fuxi_swizzle_any(mutReq, "initWithURL:cachePolicy:timeoutInterval:", (IMP)fuxi_store_mreq_init_url, &gOrigMReqInitURL, &gHookedMReqInitURL, "-[NSMutableURLRequest initWithURL:cachePolicy:timeoutInterval:]");
            fuxi_swizzle_any(mutReq, "setURL:", (IMP)fuxi_store_mreq_set_url, &gOrigMReqSetURL, &gHookedMReqSetURL, "-[NSMutableURLRequest setURL:]");
            fuxi_swizzle_any(mutReq, "ams_addCookiesForAccount:clientInfo:bag:cleanupGlobalCookies:", (IMP)fuxi_store_add_cookies4, &gOrigAddCookies4, &gHookedAddCookies4, "-[NSMutableURLRequest ams_addCookiesForAccount:...]");

            Class acctCls = objc_getClass("ACAccount");
            fuxi_swizzle_any(acctCls, "ams_storefront", (IMP)fuxi_store_ams_storefront, &gOrigStorefront, &gHookedStorefront, "-[ACAccount ams_storefront]");
            fuxi_swizzle_any(acctCls, "ams_storefrontForMediaType:", (IMP)fuxi_store_ams_storefront_media, &gOrigStorefrontMedia, &gHookedStorefrontMedia, "-[ACAccount ams_storefrontForMediaType:]");

            Class bagDs = objc_getClass("AMSBagNetworkDataSource");
            fuxi_swizzle_any(bagDs, "cachedStorefront", (IMP)fuxi_store_cached_storefront, &gOrigCachedStorefront, &gHookedCachedStorefront, "-[AMSBagNetworkDataSource cachedStorefront]");
            Class bagFix = objc_getClass("AMSBagFixedAccountProvider");
            fuxi_swizzle_any(bagFix, "bagStorefrontForAccountMediaType:", (IMP)fuxi_store_bag_sf_fixed, &gOrigBagSfFixed, &gHookedBagSfFixed, "-[AMSBagFixedAccountProvider bagStorefrontForAccountMediaType:]");
            Class bagAct = objc_getClass("AMSBagActiveAccountProvider");
            fuxi_swizzle_any(bagAct, "bagStorefrontForAccountMediaType:", (IMP)fuxi_store_bag_sf_active, &gOrigBagSfActive, &gHookedBagSfActive, "-[AMSBagActiveAccountProvider bagStorefrontForAccountMediaType:]");

            Class acctStore = objc_getClass("ACAccountStore");
            fuxi_swizzle_any(acctStore, "_ams_localiTunesAccountForAccountMediaType:updateStorefront:", (IMP)fuxi_store_acct_for_media, &gOrigAcctForMedia, &gHookedAcctForMedia, "-[ACAccountStore _ams_localiTunesAccountForAccountMediaType:updateStorefront:]");
            fuxi_swizzle_any(acctStore, "_updateStorefrontInLocalAccount:", (IMP)fuxi_store_update_sf, &gOrigUpdateSf, &gHookedUpdateSf, "-[ACAccountStore _updateStorefrontInLocalAccount:]");

            Class amsSess = objc_getClass("AMSURLSession");
            fuxi_swizzle_any(amsSess, "createDataTaskWithRequest:signpostID:activity:dataTaskCreationCompletionHandler:requestCompletionHandler:", (IMP)fuxi_store_sess_create, &gOrigSessCreate, &gHookedSessCreate, "-[AMSURLSession createDataTaskWithRequest:...] (apiToken)");
            Class tokSvc = objc_getClass("AMSMediaTokenService");
            fuxi_swizzle_any(tokSvc, "fetchMediaToken", (IMP)fuxi_store_fetch_media_token, &gOrigFetchMediaToken, &gHookedFetchMediaToken, "-[AMSMediaTokenService fetchMediaToken]");
            Class urlRes = objc_getClass("AMSURLResult");
            fuxi_swizzle_any(urlRes, "data", (IMP)fuxi_store_result_data, &gOrigResultData, &gHookedResultData, "-[AMSURLResult data] (iconArtwork)");
        }

        Class fpCtx = objc_getClass("AMSFairPlayContext");
        fuxi_swizzle_any(fpCtx, "fairplayContextIDWithError:", (IMP)fuxi_ams_fp_ctx_id, NULL, &gHookedFpCtxId, "-[AMSFairPlayContext fairplayContextIDWithError:]");
        Class amsKb = objc_getClass("AMSKeybag");
        fuxi_swizzle_any(amsKb, "fairplayContextWithError:", (IMP)fuxi_kb_fp_ctx, NULL, &gHookedKbFpCtx, "-[AMSKeybag fairplayContextWithError:]");
        fuxi_swizzle_any(amsKb, "fairplayContextWithErrorForSwift:", (IMP)fuxi_kb_fp_ctx, NULL, &gHookedKbFpCtxSwift, "-[AMSKeybag fairplayContextWithErrorForSwift:]");
        fuxi_swizzle_any(amsKb, "importDiversityBagWithData:error:", (IMP)fuxi_kb_import_div, NULL, &gHookedKbImportDiv, "-[AMSKeybag importDiversityBagWithData:error:]");
        Class ssDev = objc_getClass("SSDevice");
        fuxi_swizzle_any(ssDev, "_fairPlayDeviceTypeString", (IMP)fuxi_ss_fp_devtype, NULL, &gHookedSsFpDevType, "-[SSDevice _fairPlayDeviceTypeString]");
        Class ssvSub = objc_getClass("SSVFairPlaySubscriptionController");
        fuxi_swizzle_any(ssvSub, "_enumerateSubscriptionInfoUsingBlock:", (IMP)fuxi_ssv_sub_enum, NULL, &gHookedSsvSubEnum, "-[SSVFairPlaySubscriptionController _enumerateSubscriptionInfoUsingBlock:]");
        fuxi_swizzle_any(ssvSub, "subscriptionStatusForAccountUniqueIdentifier:", (IMP)fuxi_ssv_sub_status, NULL, &gHookedSsvSubStatus, "-[SSVFairPlaySubscriptionController subscriptionStatusForAccountUniqueIdentifier:]");
        fuxi_swizzle_any(ssvSub, "stopSubscriptionLease:", (IMP)fuxi_ssv_sub_stop, NULL, &gHookedSsvSubStop, "-[SSVFairPlaySubscriptionController stopSubscriptionLease:]");
        fuxi_swizzle_any(ssvSub, "importSubscriptionKeyBagData:returningError:", (IMP)fuxi_ssv_sub_imp1, NULL, &gHookedSsvSubImp1, "-[SSVFairPlaySubscriptionController importSubscriptionKeyBagData:returningError:]");
        fuxi_swizzle_any(ssvSub, "importSubscriptionKeyBagData:leaseInfoData:returningError:", (IMP)fuxi_ssv_sub_imp2, NULL, &gHookedSsvSubImp2, "-[SSVFairPlaySubscriptionController importSubscriptionKeyBagData:leaseInfoData:returningError:]");
        fuxi_swizzle_any(ssvSub, "generateSubscriptionBagRequestWithAccountUniqueIdentifier:transactionType:machineIDData:returningSubscriptionBagData:error:", (IMP)fuxi_ssv_sub_genbag, NULL, &gHookedSsvSubGenBag, "-[SSVFairPlaySubscriptionController generateSubscriptionBagRequest...]");
        Class ssvSap = objc_getClass("SSVFairPlaySAPContext");
        fuxi_swizzle_any(ssvSap, "initWithSAPVersion:", (IMP)fuxi_ssv_sap_ctx_init, NULL, &gHookedSsvSapInit, "-[SSVFairPlaySAPContext initWithSAPVersion:]");
        Class xpcCls = objc_getClass("NSXPCConnection");
        fuxi_swizzle_any(xpcCls, "initWithMachServiceName:options:", (IMP)fuxi_fp_xpc_init_mach, &gOrigFpXpcInitMach, &gHookedFpXpcInitMach, "-[NSXPCConnection initWithMachServiceName:options:] (fairplayd guard)");
    }

    if (gRoles & kRoleInstalld) {
        Class eb = objc_getClass("MIExecutableBundle");
        fuxi_swizzle_any(eb, "validateSinfWithError:", (IMP)fuxi_mi_validate_sinf, &gOrigMiValidateSinf, &gHookedMiValidateSinf, "-[MIExecutableBundle validateSinfWithError:]");
        Class ib = objc_getClass("MIInstallableBundle");
        fuxi_swizzle_any(ib, "finalizeInstallationWithError:", (IMP)fuxi_mi_finalize_install, &gOrigMiFinalizeInstall, &gHookedMiFinalizeInstall, "-[MIInstallableBundle finalizeInstallationWithError:]");
    }

    os_unfair_lock_unlock(&gLock);
}

static void fuxi_install_akd_aps_hook(void);

// ============================================================================
// App Store Phase 2: Variant B Plaintext IPA Rewrite + SINF Cache + installd Sync Decrypt
// ============================================================================
static id fuxi_ivar_obj(id obj, const char *name) {
    if (!obj || !name) return nil;
    Class cls = object_getClass(obj);
    Ivar iv = cls ? class_getInstanceVariable(cls, name) : NULL;
    return iv ? object_getIvar(obj, iv) : nil;
}

static uint64_t fuxi_obj_u64(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) return [(NSNumber *)obj unsignedLongLongValue];
    if ([obj isKindOfClass:NSString.class]) return strtoull([(NSString *)obj UTF8String] ?: "0", NULL, 10);
    return 0ULL;
}

static void fuxi_sinf_store(uint64_t itemId, NSString *bundleId, NSData *sinf) {
    if (!sinf || sinf.length < 64 || sinf.length > 65536) return;
    NSData *cp = [sinf copy];
    pthread_mutex_lock(&gBuyCapMu);
    if (!gSinfByItem) gSinfByItem = [NSMutableDictionary dictionary];
    if (!gSinfByBundle) gSinfByBundle = [NSMutableDictionary dictionary];
    if (itemId > 0ULL) gSinfByItem[@(itemId)] = cp;
    if (bundleId.length > 0) gSinfByBundle[bundleId] = cp;
    pthread_mutex_unlock(&gBuyCapMu);
    if (itemId > 0ULL) {
        char path[128], tmp[160];
        snprintf(path, sizeof(path), "/private/var/tmp/fuxi_sinf_%llu.bin", (unsigned long long)itemId);
        snprintf(tmp, sizeof(tmp), "%s.tmp.%d", path, (int)getpid());
        int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) {
            ssize_t w = write(fd, cp.bytes, cp.length);
            close(fd);
            if (w == (ssize_t)cp.length) {
                (void)rename(tmp, path);
            } else {
                (void)unlink(tmp);
            }
        }
    }
}

static NSData *fuxi_sinf_load(uint64_t itemId, NSString *bundleId, const char **srcOut) {
    if (srcOut) *srcOut = "none";
    pthread_mutex_lock(&gBuyCapMu);
    NSData *found = (itemId > 0ULL) ? gSinfByItem[@(itemId)] : nil;
    if (found.length >= 64) {
        pthread_mutex_unlock(&gBuyCapMu);
        if (srcOut) *srcOut = "mem_item";
        return found;
    }
    if (bundleId.length > 0) {
        found = gSinfByBundle[bundleId];
        if (found.length >= 64) {
            pthread_mutex_unlock(&gBuyCapMu);
            if (srcOut) *srcOut = "mem_bid";
            return found;
        }
    }
    pthread_mutex_unlock(&gBuyCapMu);
    if (itemId > 0ULL) {
        char path[128];
        snprintf(path, sizeof(path), "/private/var/tmp/fuxi_sinf_%llu.bin", (unsigned long long)itemId);
        NSData *disk = [NSData dataWithContentsOfFile:@(path)];
        if (disk.length >= 64 && disk.length <= 65536) {
            if (srcOut) *srcOut = "disk_tmp";
            return disk;
        }
    }
    return nil;
}

static void fuxi_set_hdr_ci(NSMutableDictionary<NSString *, NSString *> *hdrs, NSString *key, NSString *val) {
    if (!hdrs || !key || val.length == 0) return;
    NSString *existing = nil;
    for (NSString *k in hdrs) {
        if ([k caseInsensitiveCompare:key] == NSOrderedSame) {
            existing = k;
            break;
        }
    }
    if (existing) [hdrs removeObjectForKey:existing];
    hdrs[key] = val;
}

static bool fuxi_is_cloneable_buy_header(NSString *key) {
    if (!key.length) return false;
    NSString *lc = key.lowercaseString;
    if ([lc containsString:@"thinning"]) return false;
    static NSString *const kDeny[] = {
        @"host", @"content-length", @"content-type", @"connection",
        @"keep-alive", @"transfer-encoding", @"proxy-connection",
        @"te", @"trailer", @"upgrade", @"accept-encoding",
        @"cookie", @"x-apple-actionsignature",
        @"x-apple-amd", @"x-apple-amd-m", @"x-apple-amd-rinfo",
        @"x-apple-md", @"x-apple-md-m",
        @"x-apple-i-md", @"x-apple-i-md-m", @"x-apple-i-md-rinfo", @"x-apple-i-md-lu",
    };
    for (size_t i = 0; i < sizeof(kDeny) / sizeof(kDeny[0]); ++i) {
        if ([lc isEqualToString:kDeny[i]]) return false;
    }
    return true;
}

static NSString *fuxi_build_cookie_header(NSDictionary<NSString *, NSString *> *captured, NSURL *url) {
    NSMutableDictionary<NSString *, NSString *> *merged = [NSMutableDictionary dictionaryWithCapacity:32];
    if (url) {
        NSArray<NSHTTPCookie *> *stored = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:url];
        for (NSHTTPCookie *c in stored) {
            if (c.name.length > 0 && c.value.length > 0) merged[c.name] = c.value;
        }
    }
    for (NSString *k in captured) {
        NSString *v = captured[k];
        if (k.length > 0 && v.length > 0) merged[k] = v;
    }
    if (merged.count == 0) return nil;
    NSMutableArray<NSString *> *pairs = [NSMutableArray arrayWithCapacity:merged.count];
    for (NSString *k in merged) {
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", k, merged[k]]];
    }
    return [pairs componentsJoinedByString:@"; "];
}

static BOOL fuxi_fetch_variant_b_asset(uint64_t itemId, uint64_t evid,
                                       NSString **urlOut, uint64_t *fileSizeOut, uint64_t *uncompOut,
                                       NSArray<NSString *> **hashesOut, uint32_t *chunkSizeOut, NSData **sinfOut) {
    NSString *buyURL = nil;
    NSDictionary<NSString *, NSString *> *buyHdrs = nil;
    NSDictionary<NSString *, NSString *> *buyCookies = nil;
    NSDictionary *buyBody = nil;
    pthread_mutex_lock(&gBuyCapMu);
    buyURL = gWinBuyURL;
    buyHdrs = gWinBuyHdrs ? [gWinBuyHdrs copy] : nil;
    buyCookies = gWinBuyCookies ? [gWinBuyCookies copy] : nil;
    buyBody = gWinBuyBody;
    pthread_mutex_unlock(&gBuyCapMu);
    if (!buyURL.length || !buyBody.count) {
        os_log_error(gLog, "FuxiStore: VariantB abort item=%llu hasUrl=%d hasBody=%d hdrs=%lu cookies=%lu",
                     (unsigned long long)itemId, buyURL.length ? 1 : 0, buyBody.count ? 1 : 0,
                     (unsigned long)buyHdrs.count, (unsigned long)buyCookies.count);
        return NO;
    }

    NSString *itemStr = [NSString stringWithFormat:@"%llu", (unsigned long long)itemId];
    NSString *evidStr = (evid > 0ULL) ? [NSString stringWithFormat:@"%llu", (unsigned long long)evid] : nil;

    NSURL *origU = [NSURL URLWithString:buyURL];
    NSString *finURL = buyURL;
    if (origU.host.length > 0) {
        NSString *q = origU.query.length > 0 ? [NSString stringWithFormat:@"?%@", origU.query] : @"";
        finURL = [NSString stringWithFormat:@"https://%@/WebObjects/MZFinance.woa/wa/buyProduct%@", origU.host, q];
    }

    NSString *passURLs[3] = { buyURL, buyURL, finURL };
    NSString *pricingTries[3] = { @"STDRDL", nil, @"STDRDL" };
    NSString *corrSuf[3] = { @".r1", @".r2", @".r3" };
    NSString *uaOverride[3] = { nil, nil, @"Configurator/2.21 (Macintosh; OS X 27.0.1; 26A434) AppleWebKit/0625.2.5.11.6" };

    tInVariantBFetch++;
    BOOL okResult = NO;
    for (int pass = 0; pass < 3; ++pass) {
        NSMutableDictionary *body = [buyBody mutableCopy];
        if (!body[@"salableAdamId"]) body[@"salableAdamId"] = itemStr;
        if (pricingTries[pass].length > 0) body[@"pricingParameters"] = pricingTries[pass];
        body[@"needDiv"] = @"0";
        if (evidStr.length > 0 && !body[@"appExtVrsId"] && !body[@"externalVersionId"]) {
            body[@"appExtVrsId"] = evidStr;
        }
        if (body[@"mtEventTime"] != nil) {
            struct timeval tv;
            gettimeofday(&tv, NULL);
            unsigned long long ms = (unsigned long long)tv.tv_sec * 1000ULL + (unsigned long long)(tv.tv_usec / 1000);
            body[@"mtEventTime"] = [body[@"mtEventTime"] isKindOfClass:NSNumber.class] ? @(ms) : [NSString stringWithFormat:@"%llu", ms];
        }
        if ([body[@"clientCorrelationKey"] isKindOfClass:NSString.class]) {
            NSString *ck = (NSString *)body[@"clientCorrelationKey"];
            if (ck.length > 0 && ck.length < 120) {
                body[@"clientCorrelationKey"] = [ck stringByAppendingString:corrSuf[pass]];
            }
        }

        NSData *xmlBody = [NSPropertyListSerialization dataWithPropertyList:body format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
        if (xmlBody.length == 0) continue;

        NSURL *u = [NSURL URLWithString:passURLs[pass]];
        if (!u) continue;

        NSMutableDictionary<NSString *, NSString *> *hdrs = [NSMutableDictionary dictionaryWithCapacity:28];
        for (NSString *k in buyHdrs) {
            if (!fuxi_is_cloneable_buy_header(k)) continue;
            NSString *v = buyHdrs[k];
            if ([v isKindOfClass:NSString.class] && v.length > 0) {
                fuxi_set_hdr_ci(hdrs, k, v);
            }
        }
        fuxi_set_hdr_ci(hdrs, @"Content-Type", @"application/x-apple-plist");
        if (uaOverride[pass].length > 0) {
            fuxi_set_hdr_ci(hdrs, @"User-Agent", uaOverride[pass]);
        }
        NSString *cookieStr = fuxi_build_cookie_header(buyCookies, u);
        if (cookieStr.length > 0) {
            fuxi_set_hdr_ci(hdrs, @"Cookie", cookieStr);
        }

        NSDictionary *amd = fuxi_fetch_anisetted_amd();
        if (amd[@"X-Apple-AMD"]) fuxi_set_hdr_ci(hdrs, @"X-Apple-AMD", amd[@"X-Apple-AMD"]);
        if (amd[@"X-Apple-AMD-M"]) fuxi_set_hdr_ci(hdrs, @"X-Apple-AMD-M", amd[@"X-Apple-AMD-M"]);
        NSDictionary *ani = fuxi_anisetted_get_json(@"/");
        if ([ani[@"X-Apple-I-MD"] isKindOfClass:NSString.class]) fuxi_set_hdr_ci(hdrs, @"X-Apple-I-MD", ani[@"X-Apple-I-MD"]);
        if ([ani[@"X-Apple-I-MD-M"] isKindOfClass:NSString.class]) fuxi_set_hdr_ci(hdrs, @"X-Apple-I-MD-M", ani[@"X-Apple-I-MD-M"]);
        if ([ani[@"X-Apple-I-MD-RINFO"] isKindOfClass:NSString.class]) fuxi_set_hdr_ci(hdrs, @"X-Apple-I-MD-RINFO", ani[@"X-Apple-I-MD-RINFO"]);

        uint8_t sha20[CC_SHA1_DIGEST_LENGTH];
        CC_SHA1(xmlBody.bytes, (CC_LONG)xmlBody.length, sha20);
        NSData *sig = fuxi_sapd_sign([NSData dataWithBytes:sha20 length:sizeof(sha20)]);
        if (sig.length > 0) {
            fuxi_set_hdr_ci(hdrs, @"X-Apple-ActionSignature", [sig base64EncodedStringWithOptions:0]);
        }

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:15.0];
        req.HTTPMethod = @"POST";
        req.HTTPBody = xmlBody;
        for (NSString *k in hdrs) {
            NSString *v = hdrs[k];
            if ([v isKindOfClass:NSString.class] && v.length > 0) {
                [req setValue:v forHTTPHeaderField:k];
            }
        }

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 20.0;
        NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
        __block NSData *respData = nil;
        __block NSInteger httpCode = 0;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [[sess dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            (void)e;
            respData = d;
            if ([r isKindOfClass:NSHTTPURLResponse.class]) httpCode = [(NSHTTPURLResponse *)r statusCode];
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
        [sess finishTasksAndInvalidate];

        if (httpCode != 200 || respData.length == 0) {
            os_log_error(gLog, "FuxiStore: VariantB pass=%d item=%llu http=%ld len=%lu sig=%lu",
                         pass, (unsigned long long)itemId, (long)httpCode, (unsigned long)respData.length, (unsigned long)sig.length);
            continue;
        }
        id pl = [NSPropertyListSerialization propertyListWithData:respData options:0 format:NULL error:nil];
        NSDictionary *dict = [pl isKindOfClass:NSDictionary.class] ? (NSDictionary *)pl : nil;
        NSArray *songs = [dict[@"songList"] isKindOfClass:NSArray.class] ? (NSArray *)dict[@"songList"] : nil;
        NSDictionary *item = (songs.count > 0 && [songs[0] isKindOfClass:NSDictionary.class]) ? (NSDictionary *)songs[0] : nil;
        if (!item) {
            os_log_error(gLog, "FuxiStore: VariantB pass=%d item=%llu no songList (fail=%{public}@ msg=%{public}@)",
                         pass, (unsigned long long)itemId,
                         dict[@"failureType"] ?: @"",
                         dict[@"customerMessage"] ?: @"");
            continue;
        }
        NSString *assetURL = [item[@"URL"] isKindOfClass:NSString.class] ? (NSString *)item[@"URL"] : nil;
        id dp1 = item[@"dp-info"] ?: item[@"dp_info"];
        NSUInteger dpLen = [dp1 isKindOfClass:NSData.class] ? [(NSData *)dp1 length] : ([dp1 isKindOfClass:NSString.class] ? [(NSString *)dp1 length] : 0);
        if (![assetURL hasPrefix:@"https://"] || dpLen > 0) {
            os_log_error(gLog, "FuxiStore: VariantB pass=%d item=%llu rejected (url=%d dp=%lu)",
                         pass, (unsigned long long)itemId, assetURL.length > 0 ? 1 : 0, (unsigned long)dpLen);
            continue;
        }

        uint64_t fsz = 0, uncomp = 0;
        NSDictionary *ai = [item[@"asset-info"] isKindOfClass:NSDictionary.class] ? (NSDictionary *)item[@"asset-info"] : nil;
        if (ai) {
            fsz = fuxi_obj_u64(ai[@"file-size"]);
            uncomp = fuxi_obj_u64(ai[@"uncompressedSize"]) ?: fuxi_obj_u64(ai[@"uncompressed-size"]);
        }
        if (!uncomp) uncomp = fuxi_obj_u64(item[@"uncompressedSize"]) ?: fuxi_obj_u64(item[@"uncompressed-size"]);

        NSArray<NSString *> *hashes = nil;
        uint32_t csz = 0;
        NSDictionary *chunks = [item[@"chunks"] isKindOfClass:NSDictionary.class] ? (NSDictionary *)item[@"chunks"] : nil;
        if (chunks) {
            uint64_t rawCsz = fuxi_obj_u64(chunks[@"chunkSize"]);
            NSArray *hArr = [chunks[@"hashes"] isKindOfClass:NSArray.class] ? (NSArray *)chunks[@"hashes"] : nil;
            if (rawCsz > 0 && rawCsz <= UINT32_MAX && hArr.count > 0) {
                csz = (uint32_t)rawCsz;
                hashes = hArr;
            }
        }
        NSData *sinf = nil;
        NSArray *sinfs = [item[@"sinfs"] isKindOfClass:NSArray.class] ? (NSArray *)item[@"sinfs"] : nil;
        for (id se in sinfs) {
            if ([se isKindOfClass:NSDictionary.class]) {
                id sd = ((NSDictionary *)se)[@"sinf"];
                if ([sd isKindOfClass:NSData.class] && [(NSData *)sd length] > 0) {
                    sinf = (NSData *)sd;
                    break;
                }
            }
        }
        if (urlOut) *urlOut = assetURL;
        if (fileSizeOut) *fileSizeOut = fsz;
        if (uncompOut) *uncompOut = uncomp;
        if (hashesOut) *hashesOut = hashes;
        if (chunkSizeOut) *chunkSizeOut = csz;
        if (sinfOut) *sinfOut = sinf;
        okResult = YES;
        break;
    }
    tInVariantBFetch--;
    return okResult;
}

static void fuxi_app_install_dl_rewrite(id self) {
    if (tInAppDlHook != 0 || !self) return;
    tInAppDlHook++;
    @autoreleasepool {
        id pkg = fuxi_ivar_obj(self, "_package");
        id install = fuxi_ivar_obj(self, "_install");
        id pkgPropsObj = fuxi_ivar_obj(pkg, "_propertyValues");
        id instPropsObj = fuxi_ivar_obj(install, "_propertyValues");
        NSDictionary *pkgProps = [pkgPropsObj isKindOfClass:NSDictionary.class] ? (NSDictionary *)pkgPropsObj : nil;
        NSDictionary *instProps = [instPropsObj isKindOfClass:NSDictionary.class] ? (NSDictionary *)instPropsObj : nil;
        id dpObj = pkgProps[@"dp_info"];
        NSUInteger dpLen = [dpObj isKindOfClass:NSData.class] ? [(NSData *)dpObj length] : 0;
        uint64_t itemId = fuxi_obj_u64(instProps[@"item_id"]) ?: fuxi_obj_u64(instProps[@"adam_id"]);
        os_log_error(gLog, "FuxiStore: AppInstallDownloadTask enter item=%llu dp=%lu pkg=%d inst=%d",
                     (unsigned long long)itemId, (unsigned long)dpLen, pkgProps ? 1 : 0, instProps ? 1 : 0);
        if (pkgProps && instProps && dpLen > 0 && itemId > 0ULL) {
            uint64_t evid = fuxi_obj_u64(instProps[@"evid"]) ?: fuxi_obj_u64(pkgProps[@"evid"]);
            NSString *assetURL = nil;
            uint64_t fsz = 0, uncomp = 0;
            NSArray<NSString *> *hashes = nil;
            uint32_t csz = 0;
            NSData *sinf = nil;
            if (fuxi_fetch_variant_b_asset(itemId, evid, &assetURL, &fsz, &uncomp, &hashes, &csz, &sinf)) {
                NSURL *newURL = [NSURL URLWithString:assetURL];
                if (newURL) {
                    NSMutableDictionary *mut = [pkgPropsObj isKindOfClass:NSMutableDictionary.class]
                        ? (NSMutableDictionary *)pkgPropsObj : [pkgProps mutableCopy];
                    uint64_t oldDisk = fuxi_obj_u64(mut[@"disk_usage"]);
                    uint64_t estDisk = uncomp ?: (fsz ? fsz * 2ULL : oldDisk);
                    uint64_t newDisk = (estDisk > oldDisk) ? estDisk : oldDisk;
                    mut[@"package_url"] = newURL;
                    [mut removeObjectForKey:@"dp_info"];
                    [mut removeObjectForKey:@"clear_hash_array"];
                    [mut removeObjectForKey:@"data_promise_id"];
                    [mut removeObjectForKey:@"variant_id"];
                    [mut removeObjectForKey:@"bytes_offset"];
                    [mut removeObjectForKey:@"bytes_remaining"];
                    [mut removeObjectForKey:@"delta_algorithm"];
                    mut[@"compression"] = @0;
                    mut[@"streaming_zip"] = @0;
                    if (fsz > 0ULL) mut[@"bytes_total"] = @(fsz); else [mut removeObjectForKey:@"bytes_total"];
                    if (newDisk > 0ULL) mut[@"disk_usage"] = @(newDisk);
                    if (hashes.count > 0 && csz > 0u) {
                        mut[@"hash_array"] = hashes;
                        mut[@"hash_size"] = @(csz);
                        mut[@"hash_type"] = @1;
                    } else {
                        [mut removeObjectForKey:@"hash_array"];
                        [mut removeObjectForKey:@"hash_size"];
                        [mut removeObjectForKey:@"hash_type"];
                    }
                    if (sinf.length > 0) {
                        mut[@"sinf"] = sinf;
                        NSString *bid = [instProps[@"bundle_id"] isKindOfClass:NSString.class] ? (NSString *)instProps[@"bundle_id"] : nil;
                        fuxi_sinf_store(itemId, bid, sinf);
                    }
                    if (mut != pkgPropsObj) {
                        Class pkgCls = object_getClass(pkg);
                        Ivar pvIv = pkgCls ? class_getInstanceVariable(pkgCls, "_propertyValues") : NULL;
                        if (pvIv) object_setIvar(pkg, pvIv, mut);
                    }
                    os_log_error(gLog, "FuxiStore: VariantB plaintext IPA rewrite OK item=%llu bytes=%llu sinf=%lu",
                                 (unsigned long long)itemId, (unsigned long long)fsz, (unsigned long)sinf.length);
                }
            }
        }
    }
    tInAppDlHook--;
}

static void fuxi_app_install_dl_main(id self, SEL _cmd, id handler) {
    fuxi_app_install_dl_rewrite(self);
    if (gOrigAppDlMain) ((void (*)(id, SEL, id))gOrigAppDlMain)(self, _cmd, handler);
}

static void fuxi_app_install_dl_main0(id self, SEL _cmd) {
    fuxi_app_install_dl_rewrite(self);
    if (gOrigAppDlMain) ((void (*)(id, SEL))gOrigAppDlMain)(self, _cmd);
}

static void fuxi_app_install_inst_main(id self, SEL _cmd) {
    if (tInAppInstHook == 0 && self) {
        tInAppInstHook++;
        @autoreleasepool {
            id pkg = fuxi_ivar_obj(self, "_package");
            id install = fuxi_ivar_obj(self, "_install");
            id pkgPropsObj = fuxi_ivar_obj(pkg, "_propertyValues");
            id instPropsObj = fuxi_ivar_obj(install, "_propertyValues");
            if ([pkgPropsObj isKindOfClass:NSDictionary.class] && [instPropsObj isKindOfClass:NSDictionary.class]) {
                NSDictionary *instProps = (NSDictionary *)instPropsObj;
                uint64_t itemId = fuxi_obj_u64(instProps[@"item_id"]) ?: fuxi_obj_u64(instProps[@"adam_id"]);
                NSString *bid = [instProps[@"bundle_id"] isKindOfClass:NSString.class] ? (NSString *)instProps[@"bundle_id"] : nil;
                const char *src = "none";
                NSData *sinf = fuxi_sinf_load(itemId, bid, &src);
                if (sinf.length >= 64) {
                    NSMutableDictionary *mut = [pkgPropsObj isKindOfClass:NSMutableDictionary.class]
                        ? (NSMutableDictionary *)pkgPropsObj : [(NSDictionary *)pkgPropsObj mutableCopy];
                    mut[@"sinf"] = sinf;
                    [mut removeObjectForKey:@"dp_info"];
                    if (mut != pkgPropsObj) {
                        Class pkgCls = object_getClass(pkg);
                        Ivar pvIv = pkgCls ? class_getInstanceVariable(pkgCls, "_propertyValues") : NULL;
                        if (pvIv) object_setIvar(pkg, pvIv, mut);
                    }
                    os_log_error(gLog, "FuxiStore: AppInstallInstallTask injected VariantB SINF item=%llu len=%lu src=%{public}s",
                                 (unsigned long long)itemId, (unsigned long)sinf.length, src);
                }
            }
        }
        tInAppInstHook--;
    }
    if (gOrigAppInstMain) ((void (*)(id, SEL))gOrigAppInstMain)(self, _cmd);
}

static BOOL fuxi_mi_validate_sinf(id self, SEL _cmd, NSError *__autoreleasing *err) {
    NSError *localErr = nil;
    BOOL ok = gOrigMiValidateSinf ? ((BOOL (*)(id, SEL, NSError *__autoreleasing *))gOrigMiValidateSinf)(self, _cmd, &localErr) : NO;
    if (ok) {
        if (err) *err = localErr;
        return YES;
    }
    if (localErr && [localErr.domain isEqualToString:@"MIInstallerErrorDomain"] &&
        (localErr.code == 120 || localErr.code == 174)) {
        os_log_error(gLog, "FuxiInstalld: bypassed MIExecutableBundle validateSinfWithError code=%ld", (long)localErr.code);
        if (err) *err = nil;
        return YES;
    }
    if (err) *err = localErr;
    return NO;
}

static NSString *fuxi_mi_resolve_app_path(id installable) {
    @try {
        id bc = [installable respondsToSelector:sel_registerName("bundleContainer")]
            ? ((id (*)(id, SEL))objc_msgSend)(installable, sel_registerName("bundleContainer")) : nil;
        id bun = [installable respondsToSelector:sel_registerName("bundle")]
            ? ((id (*)(id, SEL))objc_msgSend)(installable, sel_registerName("bundle")) : nil;
        NSURL *u = nil;
        if (bun && [bun respondsToSelector:sel_registerName("bundleURL")]) {
            u = ((id (*)(id, SEL))objc_msgSend)(bun, sel_registerName("bundleURL"));
        }
        if ((!u || !u.path.length) && bc && [bc respondsToSelector:sel_registerName("containerURL")]) {
            NSURL *cu = ((id (*)(id, SEL))objc_msgSend)(bc, sel_registerName("containerURL"));
            NSString *cpath = cu.path;
            if (cpath.length > 0) {
                NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cpath error:nil];
                for (NSString *e in entries) {
                    if ([e.lowercaseString hasSuffix:@".app"]) {
                        return [cpath stringByAppendingPathComponent:e];
                    }
                }
            }
        }
        if (u.path.length > 0 && [u.path.lowercaseString hasSuffix:@".app"]) {
            return u.path;
        }
    } @catch (NSException *ex) {}
    return nil;
}

static BOOL fuxi_mi_finalize_install(id self, SEL _cmd, NSError *__autoreleasing *err) {
    BOOL ok = gOrigMiFinalizeInstall ? ((BOOL (*)(id, SEL, NSError *__autoreleasing *))gOrigMiFinalizeInstall)(self, _cmd, err) : NO;
    if (ok && access("/private/var/db/fuxi-fairplay/.fpdec_armed", F_OK) == 0) {
        @autoreleasepool {
            NSString *appPath = fuxi_mi_resolve_app_path(self);
            if (appPath.length > 0 &&
                ([appPath hasPrefix:@"/private/var/containers/Bundle/Application/"] ||
                 [appPath hasPrefix:@"/var/containers/Bundle/Application/"])) {
                NSData *reqJson = [NSJSONSerialization dataWithJSONObject:@{ @"bundle": appPath } options:0 error:nil];
                if (reqJson.length > 0) {
                    int st = 0, e = 0;
                    NSData *resp = fuxi_http_request_raw("127.0.0.1", 6969, "POST", "/v1/fairplay/decrypt", reqJson, 2000, 60, &st, &e);
                    NSString *respStr = resp.length ? [[NSString alloc] initWithData:resp encoding:NSUTF8StringEncoding] : @"";
                    os_log_error(gLog, "FuxiInstalld: sync fpdec bundle=%{public}@ http=%d err=%d resp=%{public}@",
                                 appPath, st, e, respStr ?: @"");
                }
            }
        }
    }
    return ok;
}

static void fuxi_image_added(const struct mach_header *mh, intptr_t slide) {
    (void)mh;
    (void)slide;
    fuxi_install_hooks();
    const char *p = getprogname();
    if (p && !strcmp(p, "akd")) fuxi_install_akd_aps_hook();
}

/* Redwood akd APNs fast-nil guard + cmd=100 suppression:
 * NEVER fabricate a fake APNs token — a fake token tricks akd into entering the
 * 600s APNs-push Piggybacking circle flow (PiggyCircleRequest waiting forever for
 * an APNs reply that can never arrive). Instead, probe [_apsConnection publicToken]
 * on _pushServiceQueue: if nil, return nil immediately (zero 30s APSTokenPopulate
 * stall AND lets akd use direct HTTPS 2FA/SMS); if a real token exists, pass through. */
static NSData *(*orig_ak_public_aps_token)(id, SEL) = nullptr;
static BOOL (*orig_ak_should_process_push)(id, SEL, id, id) = nullptr;
static __thread int t_in_ak_aps_probe = 0;
static uint32_t g_ak_aps_skip_log_cnt = 0;

static NSData *fuxi_ak_public_aps_token(id self, SEL _cmd) {
    if (t_in_ak_aps_probe > 0 || !self) {
        return orig_ak_public_aps_token ? orig_ak_public_aps_token(self, _cmd) : nil;
    }
    Class cls = object_getClass(self);
    Ivar q_ivar = cls ? class_getInstanceVariable(cls, "_pushServiceQueue") : NULL;
    Ivar conn_ivar = cls ? class_getInstanceVariable(cls, "_apsConnection") : NULL;
    if (!q_ivar || !conn_ivar || ivar_getOffset(q_ivar) <= 0 || ivar_getOffset(conn_ivar) <= 0) {
        return orig_ak_public_aps_token ? orig_ak_public_aps_token(self, _cmd) : nil;
    }
    id q_obj = object_getIvar(self, q_ivar);
    if (!q_obj) {
        return orig_ak_public_aps_token ? orig_ak_public_aps_token(self, _cmd) : nil;
    }
    dispatch_queue_t q = (dispatch_queue_t)q_obj;
    __block BOOL hasConn = NO;
    __block BOOL hasTok = NO;
    SEL pubSel = sel_registerName("publicToken");

    t_in_ak_aps_probe++;
    const char *curLbl = dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL);
    const char *qLbl = dispatch_queue_get_label(q);
    if (curLbl && qLbl && qLbl[0] && !strcmp(curLbl, qLbl)) {
        id conn = object_getIvar(self, conn_ivar);
        hasConn = (conn != nil);
        if (conn && [conn respondsToSelector:pubSel]) {
            NSData *tok = ((NSData *(*)(id, SEL))objc_msgSend)(conn, pubSel);
            hasTok = (tok != nil);
        }
    } else {
        dispatch_sync(q, ^{
            id conn = object_getIvar(self, conn_ivar);
            hasConn = (conn != nil);
            if (conn && [conn respondsToSelector:pubSel]) {
                NSData *tok = ((NSData *(*)(id, SEL))objc_msgSend)(conn, pubSel);
                hasTok = (tok != nil);
            }
        });
    }
    t_in_ak_aps_probe--;

    if (hasConn && hasTok) {
        return orig_ak_public_aps_token ? orig_ak_public_aps_token(self, _cmd) : nil;
    }
    if (__atomic_fetch_add(&g_ak_aps_skip_log_cnt, 1, __ATOMIC_RELAXED) < 8) {
        os_log_error(gLog, "FuxiAppleID: akd _publicAPSToken fast-nil (conn=%d, bypass 30s stall & 600s APNs piggybacking)", hasConn ? 1 : 0);
    }
    return nil;
}

static BOOL fuxi_ak_should_process_push(id self, SEL _cmd, id message, id account) {
    if (message) {
        SEL cmdSel = sel_registerName("command");
        if ([message respondsToSelector:cmdSel]) {
            NSUInteger cmd = ((NSUInteger (*)(id, SEL))objc_msgSend)(message, cmdSel);
            if (cmd == 100) {
                os_log_error(gLog, "FuxiAppleID: akd suppress 2FA login-code push cmd=100 (non-SEP)");
                return NO;
            }
        }
    }
    return orig_ak_should_process_push ? orig_ak_should_process_push(self, _cmd, message, account) : NO;
}

static void fuxi_install_akd_aps_hook(void) {
    static bool done = false;
    if (done) return;
    Class cls = objc_getClass("AKAppleIDPushHelperService");
    if (!cls) return;
    int cnt = 0;
    Method m = class_getInstanceMethod(cls, sel_registerName("_publicAPSToken"));
    if (m) {
        orig_ak_public_aps_token = (NSData *(*)(id, SEL))method_getImplementation(m);
        method_setImplementation(m, (IMP)fuxi_ak_public_aps_token);
        cnt++;
    }
    Method mp = class_getInstanceMethod(cls, sel_registerName("_shouldProcessPushMessage:withAccount:"));
    if (mp) {
        orig_ak_should_process_push = (BOOL (*)(id, SEL, id, id))method_getImplementation(mp);
        method_setImplementation(mp, (IMP)fuxi_ak_should_process_push);
        cnt++;
    }
    done = true;
    os_log_error(gLog, "FuxiAppleID: hooked AKAppleIDPushHelperService in akd (count=%d, fast-nil + cmd100 guard)", cnt);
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
    } else if (!strcmp(prog, "accountsd")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleBagShim | kRoleFairPlayUA | kRoleAnisette | kRoleMescal | kRoleStoreCatalog;
    } else if (!strcmp(prog, "appstored") || !strcmp(prog, "itunesstored") ||
               !strcmp(prog, "amsaccountsd") || !strcmp(prog, "AppStore") ||
               !strcmp(prog, "jetpackassetd") || !strcmp(prog, "MobileStore") ||
               !strcmp(prog, "Podcasts") || !strcmp(prog, "Music") ||
               !strcmp(prog, "amsengagementd") || !strcmp(prog, "storekitd") ||
               !strcmp(prog, "itunescloudd")) {
        gRoles = kRoleKeychain | kRoleBagShim | kRoleFairPlayUA | kRoleAnisette | kRoleMescal | kRoleStoreCatalog;
    } else if (!strcmp(prog, "appleaccountd")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleAnisette;
    } else if (!strcmp(prog, "Preferences")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleFairPlayUA | kRoleAnisette | kRoleMescal;
    } else if (!strcmp(prog, "Weather") || !strcmp(prog, "weatherd") || !strcmp(prog, "WeatherWidget") ||
               !strcmp(prog, "Stocks") || !strcmp(prog, "StocksWidget")) {
        gRoles = kRoleMescal;
    } else if (!strcmp(prog, "ind") || !strcmp(prog, "familycircled") || !strcmp(prog, "cloudd")) {
        gRoles = kRoleKeychain | kRoleAbsinthe | kRoleAnisette;
    } else if (!strcmp(prog, "installd")) {
        gRoles = kRoleInstalld;
    }
    if (gRoles != kRoleNone) {
        os_log_error(gLog, "FuxiAppleID: loaded in %{public}s roles=0x%x", prog, gRoles);
        fuxi_install_hooks();
        _dyld_register_func_for_add_image(fuxi_image_added);
    }
}
