// fuxi round 258 probe: why a third-party WKWebView cannot find WebKit's ExtensionKit extensions (LaunchServices -10814) while
// Safari can. Loaded into lsd and MobileSafari as /usr/lib/libFuxiWebProbe.dylib, and compiled into libFuxiGLProbe.dylib for
// bili-universal. Everything goes to os_log as "fuxi-web ..." for fuxi-logdump.
//  1. every sandbox_check / sandbox_check_by_audit_token whose path touches cryptex, preboot, ExtensionKit, WebKit or ngpu,
//     with the checked pid, operation, flags and result (lsd filters records by the client's sandbox without any report);
//  2. five seconds after launch (apps only): stat, access, realpath and a no-report sandbox_check of each place WebKit's
//     WebContent extension can be reached through;
//  3. the same moment: LaunchServices' own answer for WebKit's three extensions (record, URL, error) and a bundle-record lookup.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#include <os/lock.h>
#include <mach/message.h>
#include <mach-o/dyld.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

@interface NSObject (FuxiWebLS)
- (instancetype)initWithBundleIdentifier:(NSString *)identifier error:(NSError **)error;
+ (id)bundleRecordWithBundleIdentifier:(NSString *)identifier allowPlaceholder:(BOOL)placeholder error:(NSError **)error;
- (NSURL *)URL;
@end

#define WLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "fuxi-web " fmt, ##__VA_ARGS__)

#ifndef FUXI_WEB_INTERPOSE
#define FUXI_WEB_INTERPOSE(replacement, original) \
    __attribute__((used)) static struct {const void *r; const void *o;} _interpose_##replacement \
    __attribute__((section("__DATA,__interpose"))) = {(const void *)(unsigned long)&replacement, (const void *)(unsigned long)&original}
#endif

extern int sandbox_check(pid_t pid, const char *operation, int type, ...);
extern int sandbox_check_by_audit_token(audit_token_t token, const char *operation, int type, ...);

static _Atomic int fuxiWebLogged;
static bool fuxiWebInteresting(const char *s)
{
    return s && (strstr(s, "Cryptex") || strstr(s, "ExtensionKit") || strstr(s, "preboot") || strstr(s, "WebKit") ||
                 strstr(s, "/ngpu") || strstr(s, "WebContent"));
}
// SANDBOX_FILTER_PATH is 1; the high bits carry flags (no-report, canonical, ...).
static bool fuxiWebIsPath(int type) {return (type & 0xffff) == 1;}

static int fuxi_web_sandbox_check(pid_t pid, const char *operation, int type, ...)
{
    va_list ap; va_start(ap, type); const void *arg = va_arg(ap, const void *); va_end(ap);
    const int r = sandbox_check(pid, operation, type, arg);
    if (fuxiWebIsPath(type) && fuxiWebInteresting((const char *)arg) && atomic_fetch_add(&fuxiWebLogged, 1) < 600)
        WLOG("sbcheck pid %d op %{public}s type %#x -> %d errno %d path %{public}s", pid, operation ?: "?", type, r, r < 0 ? errno : 0,
             (const char *)arg);
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_web_sandbox_check, sandbox_check);

static int fuxi_web_sandbox_check_by_audit_token(audit_token_t token, const char *operation, int type, ...)
{
    va_list ap; va_start(ap, type); const void *arg = va_arg(ap, const void *); va_end(ap);
    const int r = sandbox_check_by_audit_token(token, operation, type, arg);
    if (fuxiWebIsPath(type) && fuxiWebInteresting((const char *)arg) && atomic_fetch_add(&fuxiWebLogged, 1) < 600)
        WLOG("sbcheck-token pid %d op %{public}s type %#x -> %d errno %d path %{public}s", (pid_t)token.val[5], operation ?: "?",
             type, r, r < 0 ? errno : 0, (const char *)arg);
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_web_sandbox_check_by_audit_token, sandbox_check_by_audit_token);

static void fuxiWebPaths(void)
{
    static const char *const paths[] = {
        "/System/Cryptexes/OS/System/Library/ExtensionKit/Extensions/WebContentExtension.appex",
        "/System/Cryptexes/OS/System/Library/ExtensionKit/Extensions/WebContentExtension.appex/Info.plist",
        "/System/Library/ExtensionKit/Extensions/WebContentExtension.appex",
        "/private/preboot/Cryptexes/OS/System/Library/ExtensionKit/Extensions/WebContentExtension.appex/Info.plist",
        "/private/var/ngpu/preboot/Cryptexes/OS/System",
        "/System/Cryptexes/OS",
        "/private/preboot/Cryptexes/OS",
    };
    for (size_t i = 0; i < sizeof paths / sizeof paths[0]; ++i) {
        struct stat st; const int s = stat(paths[i], &st); const int se = s ? errno : 0;
        const int a = access(paths[i], R_OK); const int ae = a ? errno : 0;
        char real[PATH_MAX] = {}; const char *rp = realpath(paths[i], real); const int re = rp ? 0 : errno;
        const int sb = sandbox_check(getpid(), "file-read-data", 1, paths[i]);
        WLOG("path %{public}s stat %d/%d access %d/%d sbcheck %d real %{public}s (%d)", paths[i], s, se, a, ae, sb, rp ? real : "-", re);
    }
}

// r261: the attributes LaunchServices could use to hide a record from a third-party app.
static NSString *fuxiWebAttrs(id record)
{
    if (!record) return @"-";
    NSMutableString *s = [NSMutableString string];
    for (NSString *key in @[@"developerType", @"platform", @"isPlaceholder", @"isSystemPlaceholder", @"bundleIdentifier",
                            @"extensionPointRecord.identifier", @"containingBundleRecord.bundleIdentifier", @"executableURL.path",
                            @"SDKVersion", @"typeForInstallMachinery", @"isProfileValidated", @"isBeta", @"compatibilityState"]) {
        id v = nil;
        @try {v = [record valueForKeyPath:key];} @catch (NSException *e) {v = @"<n/a>";}
        [s appendFormat:@" %@=%@", key, v ?: @"nil"];
    }
    return s;
}
static void fuxiWebRecords(void)
{
    Class extension = NSClassFromString(@"LSApplicationExtensionRecord");
    Class bundle = NSClassFromString(@"LSBundleRecord");
    for (NSString *identifier in @[@"com.apple.WebKit.WebContent", @"com.apple.WebKit.Networking", @"com.apple.WebKit.GPU"]) {
        NSError *error = nil; id record = nil;
        // r258 crash: an init called through a cast objc_msgSend lost ARC's consumed-self / returns-retained rules (over-release).
        if (extension && [extension instancesRespondToSelector:@selector(initWithBundleIdentifier:error:)])
            record = [[extension alloc] initWithBundleIdentifier:identifier error:&error];
        NSURL *url = [record respondsToSelector:@selector(URL)] ? [record URL] : nil;
        WLOG("ls extension %{public}@ -> %{public}s url %{public}@ error %{public}@ %ld", identifier, record ? "found" : "MISSING",
             url.path ?: @"-", error.domain ?: @"-", (long)error.code);
        if (record) WLOG("ls extension %{public}@ attrs%{public}@", identifier, fuxiWebAttrs(record));
        error = nil; id b = nil;
        if (bundle && [bundle respondsToSelector:@selector(bundleRecordWithBundleIdentifier:allowPlaceholder:error:)])
            b = [bundle bundleRecordWithBundleIdentifier:identifier allowPlaceholder:NO error:&error];
        NSURL *burl = [b respondsToSelector:@selector(URL)] ? [b URL] : nil;
        WLOG("ls bundle %{public}@ -> %{public}@ url %{public}@ error %{public}@ %ld", identifier, b ? NSStringFromClass([b class]) : @"MISSING",
             burl.path ?: @"-", error.domain ?: @"-", (long)error.code);
        if (b) WLOG("ls bundle %{public}@ attrs%{public}@", identifier, fuxiWebAttrs(b));
    }
}


// ---- r263: how lsd decides a cryptex is trusted (LaunchServices records WebKit's extensions with developerType -1) ----
// In lsd only: every statfs / fstatfs / getattrlist / fgetattrlist / fsctl / ffsctl / realpath on a cryptex or preboot path, with
// what came back. lsd registers cryptex content in its first seconds, before fuxi-logdump streams, so the lines are kept (300 at most)
// and printed at 90 s and again at 180 s.
#include <sys/mount.h>
#include <sys/attr.h>
extern int fsctl(const char *, unsigned long, void *, unsigned int);
extern int ffsctl(int, unsigned long, void *, unsigned int);
#include <fcntl.h>
static bool gFuxiInLsd;
static NSMutableArray<NSString *> *gFuxiKept;
static os_unfair_lock gFuxiKeptLock = OS_UNFAIR_LOCK_INIT;
static void fuxiKeep(NSString *line)
{
    os_unfair_lock_lock(&gFuxiKeptLock);
    if (!gFuxiKept) gFuxiKept = [NSMutableArray array];
    if (gFuxiKept.count < 300) [gFuxiKept addObject:line];
    os_unfair_lock_unlock(&gFuxiKeptLock);
}
// r265: the App cryptex does not exist here and lsd looks it up hundreds of times; those lines filled the 300 in r263/r264.
static bool fuxiCryptexPath(const char *p) {return p && (strstr(p, "Cryptex") || strstr(p, "preboot")) && !strstr(p, "Cryptexes/App");}
static bool fuxiFdPath(int fd, char *out) {return fcntl(fd, F_GETPATH, out) != -1 && fuxiCryptexPath(out);}
static void fuxiKeepStatfs(const char *what, const char *path, int r, const struct statfs *s)
{
    fuxiKeep([NSString stringWithFormat:@"%s %s -> %d errno %d fs %s flags %#x on %s from %s fsid %x:%x owner %u type %u sub %u", what,
              path, r, r ? errno : 0, r ? "-" : s->f_fstypename, r ? 0 : s->f_flags, r ? "-" : s->f_mntonname,
              r ? "-" : s->f_mntfromname, r ? 0 : s->f_fsid.val[0], r ? 0 : s->f_fsid.val[1], r ? 0 : s->f_owner, r ? 0 : s->f_type,
              r ? 0 : s->f_fssubtype]);
}
static int fuxi_statfs(const char *path, struct statfs *s)
{
    const int r = statfs(path, s);
    if (gFuxiInLsd && fuxiCryptexPath(path)) {const int e = errno; fuxiKeepStatfs("statfs", path, r, s); errno = e;}
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_statfs, statfs);
static int fuxi_fstatfs(int fd, struct statfs *s)
{
    const int r = fstatfs(fd, s);
    char p[MAXPATHLEN];
    if (gFuxiInLsd && fuxiFdPath(fd, p)) {const int e = errno; fuxiKeepStatfs("fstatfs", p, r, s); errno = e;}
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_fstatfs, fstatfs);
static void fuxiKeepAttr(const char *what, const char *path, int r, const struct attrlist *a, const void *buf, size_t size)
{
    const uint32_t *w = (const uint32_t *)buf;
    // r265: the whole reply (up to 96 bytes) so a returned volume UUID can be read
    NSMutableString *hex = [NSMutableString string];
    if (!r) for (size_t i = 0; i < MIN(size, (size_t)96) && i < (size_t)w[0]; ++i) [hex appendFormat:@"%02x", ((const uint8_t *)buf)[i]];
    fuxiKeep([NSString stringWithFormat:@"%s %s raw %@", what, path, hex]);
    fuxiKeep([NSString stringWithFormat:@"%s %s -> %d errno %d common %#x vol %#x dir %#x file %#x fork %#x | %08x %08x %08x %08x %08x %08x %08x %08x",
              what, path, r, r ? errno : 0, a ? a->commonattr : 0, a ? a->volattr : 0, a ? a->dirattr : 0, a ? a->fileattr : 0,
              a ? a->forkattr : 0, (!r && size >= 32) ? w[0] : 0, (!r && size >= 32) ? w[1] : 0, (!r && size >= 32) ? w[2] : 0,
              (!r && size >= 32) ? w[3] : 0, (!r && size >= 32) ? w[4] : 0, (!r && size >= 32) ? w[5] : 0,
              (!r && size >= 32) ? w[6] : 0, (!r && size >= 32) ? w[7] : 0]);
}
static int fuxi_getattrlist(const char *path, struct attrlist *a, void *buf, size_t size, unsigned int options)
{
    const int r = getattrlist(path, a, buf, size, options);
    if (gFuxiInLsd && fuxiCryptexPath(path)) {const int e = errno; fuxiKeepAttr("getattrlist", path, r, a, buf, size); errno = e;}
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_getattrlist, getattrlist);
static int fuxi_fgetattrlist(int fd, struct attrlist *a, void *buf, size_t size, unsigned int options)
{
    const int r = fgetattrlist(fd, a, buf, size, options);
    char p[MAXPATHLEN];
    if (gFuxiInLsd && fuxiFdPath(fd, p)) {const int e = errno; fuxiKeepAttr("fgetattrlist", p, r, a, buf, size); errno = e;}
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_fgetattrlist, fgetattrlist);
static int fuxi_fsctl(const char *path, unsigned long cmd, void *data, unsigned int options)
{
    const int r = fsctl(path, cmd, data, options);
    if (gFuxiInLsd && fuxiCryptexPath(path)) {
        const int e = errno;
        fuxiKeep([NSString stringWithFormat:@"fsctl %s cmd %#lx -> %d errno %d data %08x", path, cmd, r, r ? e : 0,
                  (!r && data) ? *(const uint32_t *)data : 0]);
        errno = e;
    }
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_fsctl, fsctl);
static int fuxi_ffsctl(int fd, unsigned long cmd, void *data, unsigned int options)
{
    const int r = ffsctl(fd, cmd, data, options);
    char p[MAXPATHLEN];
    if (gFuxiInLsd && fuxiFdPath(fd, p)) {
        const int e = errno;
        fuxiKeep([NSString stringWithFormat:@"ffsctl %s cmd %#lx -> %d errno %d data %08x", p, cmd, r, r ? e : 0,
                  (!r && data) ? *(const uint32_t *)data : 0]);
        errno = e;
    }
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_ffsctl, ffsctl);
#include <sys/sysctl.h>
static bool fuxiSysctlWanted(const char *n)
{
    return n && (strcasestr(n, "preboot") || strcasestr(n, "cryptex") || strcasestr(n, "uuid") || strcasestr(n, "boot"));
}
static int fuxi_sysctlbyname(const char *name, void *old, size_t *oldlen, void *newp, size_t newlen)
{
    const int r = sysctlbyname(name, old, oldlen, newp, newlen);
    if (gFuxiInLsd && fuxiSysctlWanted(name)) {
        const int e = errno;
        NSString *v = @"-";
        if (!r && old && oldlen && *oldlen) {
            const uint8_t *b = old; bool text = true;
            for (size_t i = 0; i + 1 < *oldlen; ++i) if (b[i] < 0x20 || b[i] > 0x7e) {text = false; break;}
            if (text) v = [NSString stringWithFormat:@"\"%.*s\"", (int)MIN(*oldlen, (size_t)120), b];
            else {NSMutableString *h = [NSMutableString string]; for (size_t i = 0; i < MIN(*oldlen, (size_t)32); ++i) [h appendFormat:@"%02x", b[i]]; v = h;}
        }
        fuxiKeep([NSString stringWithFormat:@"sysctl %s -> %d errno %d len %zu value %@", name, r, r ? e : 0, oldlen ? *oldlen : 0, v]);
        errno = e;
    }
    return r;
}
FUXI_WEB_INTERPOSE(fuxi_sysctlbyname, sysctlbyname);
static void fuxiDumpKept(const char *when)
{
    os_unfair_lock_lock(&gFuxiKeptLock);
    NSArray<NSString *> *lines = [gFuxiKept copy];
    os_unfair_lock_unlock(&gFuxiKeptLock);
    WLOG("lsd kept %lu lines (%{public}s)", (unsigned long)lines.count, when);
    unsigned n = 0;
    for (NSString *line in lines) {WLOG("lsd #%u %{public}@", ++n, line); usleep(2000);}
}

__attribute__((constructor)) static void fuxiWebStart(void)
{
    const char *name = getprogname();
    WLOG("loaded in %{public}s[%d] uid %d", name, getpid(), getuid());
    if (!strcmp(name, "lsd")) {
        gFuxiInLsd = true;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {fuxiWebPaths(); fuxiDumpKept("90s");}
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {fuxiDumpKept("180s");}
        });
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {fuxiWebPaths(); fuxiWebRecords();}
    });
}
