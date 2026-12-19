// SPDX-License-Identifier: MIT
// fuxi iOS 27 log dump (2026-12-05), after the iOS 17 port's package/fuxi-logdump.m (ljhhkx529/unixnu-fuxi 99f33e2).
//
// The unified log is not persisted on this port, so its history cannot be read; the live stream can (what `log stream` uses:
// LoggingSupport's os_activity_stream). This daemon follows it and keeps the messages of the processes behind Apple's online
// services (App Store, accounts, FairPlay, activation, push, attestation, weather, location, trust), and prints them:
//   - to stdout, which the launchd job hands to /dev/console: the serial capture carries them as "FXLOG" lines (rate limited,
//     the console is a slow line; errors and faults go first);
//   - to /private/var/db/fuxi-logdump.log (capped), for a later look.
// Optional: /private/var/ngpu/etc/logdump/processes.txt, one process name (or path part) per line, replaces the built-in list.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

// The public ActivityStreamAPI.h entry, with the extra word the iOS 17 port found after proc_id; which of the two layouts this
// system uses is decided per entry from where the image path pointer is (see imagePath).
typedef struct fx_stream_entry {
    uint32_t type;
    int32_t pid;
    uint64_t proc_id;
    uint64_t word16;
    uint64_t word24;
    uint64_t word32;
    uint64_t word40;
    uint64_t word48;
    uint64_t word56;
    uint8_t rest[];
} fx_stream_entry;
typedef bool (^fx_stream_block)(fx_stream_entry *entry, int error);

static const char *const kDefaultProcesses[] = {
    "wifid", "WiFiPolicy", "wifianalyticsd", "wifip2pd", "configd", "ipconfig", "Preferences", "symptomsd",
    "appstored", "AppStore", "storekitd", "itunesstored", "akd", "adid", "fairplayd", "fairplayd.H2", "fairplaydeviceidentityd", "MobileGestaltHelper", "mobilegestalt-helper", "mobileactivationd", "apsd",
    "identityservicesd", "accountsd", "appattestd", "devicecheckd", "DeviceCheck", "trustd", "weatherd", "Weather",
    "WeatherKit", "WeatherWidget", "geod", "locationd", "nsurlsessiond", "CommCenter", "networkserviceproxy", "AuthKit", "AppleIDAuth",
    "gamed", "cloudd", "itunescloudd", "searchpartyd", "softwareupdated", "mobileassetd", "nehelper", "nesessionmanager",
    "dmd", "remotemanagementd", "Setup", "lockdownd", "absd", "keybagd", "securityd", "coreauthd",
};
static char gProcesses[64][48];
static unsigned gProcessCount;
static FILE *gFile;
static size_t gFileBytes;
static const size_t kFileCap = 4u << 20;

static void loadProcesses(void)
{
    FILE *f = fopen("/private/var/ngpu/etc/logdump/processes.txt", "r");
    char line[64];
    while (f && fgets(line, sizeof line, f) && gProcessCount < 64) {
        line[strcspn(line, "\r\n#")] = 0;
        if (line[0]) strlcpy(gProcesses[gProcessCount++], line, sizeof gProcesses[0]);
    }
    if (f) fclose(f);
    if (gProcessCount) return;
    for (unsigned i = 0; i < sizeof kDefaultProcesses / sizeof kDefaultProcesses[0] && i < 64; ++i)
        strlcpy(gProcesses[gProcessCount++], kDefaultProcesses[i], sizeof gProcesses[0]);
}

static bool plausible(uint64_t p)
{
    return p >= 0x100000000ULL && p < 0x1000000000ULL;   // strings need not be aligned (round 19 kept nothing)
}

// The image path: at word40 in the layout with the extra word, else at word32. A pointer counts when it is plausible and
// points at "/". *messageOffset gets where the log message starts.
static const char *imagePath(const fx_stream_entry *e, size_t *messageOffset)
{
    // fuxi round 22: the iOS 27 entry is packed on 4 bytes (round 21 raw dump): pointers at 20 and 28. The message is taken
    // to follow the path pointer by 24 bytes, as in the older layouts (path +24 = message).
    static const size_t at[] = {28, 20, 40, 32};
    for (unsigned k = 0; k < 4; ++k) {
        uint64_t p;
        memcpy(&p, (const uint8_t *)e + at[k], 8);
        if (plausible(p) && *(const char *)(uintptr_t)p == '/') {*messageOffset = at[k] + 24; return (const char *)(uintptr_t)p;}
    }
    return NULL;
}

// round 263: "!name" in processes.txt takes only that process's "fuxi-web " probe lines (quiet), nothing else of it.
static bool gQuiet;
static bool wanted(const char *path)
{
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;
    gQuiet = false;
    for (unsigned i = 0; i < gProcessCount; ++i) {
        if (gProcesses[i][0] == '!' && !strcmp(name, gProcesses[i] + 1)) {gQuiet = true; return true;}
        if (!strcmp(name, gProcesses[i])) return true;
        if (strchr(gProcesses[i], '/') && strstr(path, gProcesses[i])) return true;
    }
    return false;
}

static bool urgent(const char *text)
{
    static const char *const words[] = {"rror", "ail", "fault", "ault", "denied", "Denied", "nvalid", "nable to", "annot",
                                        "imeout", "imed out", "rejected", "not allowed", "unsupported", "nsupported", "-1"};
    for (unsigned i = 0; i < sizeof words / sizeof words[0]; ++i) if (strstr(text, words[i])) return true;
    return false;
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + t.tv_nsec / 1e9;
}

extern void fxSensorsStart(void);   // fuxi-sensord.m

int main(void)
{
    @autoreleasepool {
        // fuxi round 19: launchd did not start the job with StandardOutPath /dev/console (no AMFI exec line in round 18);
        // the console is opened here instead.
        const int console = open("/dev/console", O_WRONLY | O_NOCTTY);
        if (console >= 0) {dup2(console, 1); dup2(console, 2); if (console > 2) close(console);}
        setvbuf(stdout, NULL, _IOLBF, 0);
        fxSensorsStart();
        // r404: this job also feeds the compass and the light sensor, so it always runs; the log relay (it keeps diagnosticd and logd
        // busy) only starts when the add-on carries etc/logdump/relay.
        if (access("/private/var/ngpu/etc/logdump/relay", F_OK) != 0) dispatch_main();
        loadProcesses();
        gFile = fopen("/private/var/db/fuxi-logdump.log", "w");
        void *ls = dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW);
        void *(*forPid)(pid_t, uint32_t, fx_stream_block) = ls ? (void *(*)(pid_t, uint32_t, fx_stream_block))dlsym(ls, "os_activity_stream_for_pid") : NULL;
        void (*resume)(void *) = ls ? (void (*)(void *))dlsym(ls, "os_activity_stream_resume") : NULL;
        char *(*formatted)(void *) = ls ? (char *(*)(void *))dlsym(ls, "os_log_copy_formatted_message") : NULL;
        printf("FXLOG start: LoggingSupport %d stream %d resume %d format %d file %d processes %u\n", ls != NULL, forPid != NULL,
               resume != NULL, formatted != NULL, gFile != NULL, gProcessCount);
        {   // fuxi round 79: MobileGestalt identity + activation answers for Apple ID / FairPlay / system-app networking diagnosis
            void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
            CFTypeRef (*copyAnswer)(CFStringRef) = mg ? (CFTypeRef (*)(CFStringRef))dlsym(mg, "MGCopyAnswer") : NULL;
            NSArray *keys = @[@"ProductType", @"HWModelStr", @"DeviceClass", @"UniqueChipID", @"DieId",
                              @"SerialNumber", @"MLBSerialNumber", @"UniqueDeviceID", @"ActivationState",
                              @"WifiAddress", @"RegionCode", @"ProductVersion", @"BuildVersion"];
            for (NSString *key in keys) {
                CFTypeRef v = copyAnswer ? copyAnswer((__bridge CFStringRef)key) : NULL;
                printf("FXLOG mg %s = %s\n", key.UTF8String, v ? [[(__bridge id)v description] UTF8String] : "(null)");
                if (v) CFRelease(v);
            }
        }
        if (!forPid || !resume || !formatted) {sleep(3600); return 1;}
        static double windowStart;
        static unsigned windowLines, dropped, layoutA, layoutB, seen, kept;
        const double started = now();
        // 0x100 | 0x20: process info and log messages (the iOS 17 port's flags)
        void *stream = forPid(-1, 0x100 | 0x20, ^bool(fx_stream_entry *entry, int error) {
            if (error || !entry) return true;
            static unsigned raw;
            if (raw < 3) {   // calibration: the first events raw, whatever their type
                ++raw;
                const uint64_t *w = (const uint64_t *)(const void *)entry;
                printf("FXLOG raw type %#x pid %d w", entry->type, entry->pid);
                for (unsigned k = 1; k < 16; ++k) printf(" %llx", (unsigned long long)w[k]);
                printf("\n");
            }
            if (entry->type != 0x400 && entry->type != 0x480) return true;
            size_t offset = 0;
            const char *path = imagePath(entry, &offset);
            if (!path) return true;
            ++seen;
            if (seen <= 15) printf("FXLOG path @%zu %.80s\n", offset - 24, path);
            if (!wanted(path)) return true;
            if (offset == 52) ++layoutA; else ++layoutB;
            char *text = formatted((uint8_t *)entry + offset);
            if (!text) return true;
            if (gQuiet && !strstr(text, "fuxi-web ")) {free(text); return true;}
            ++kept;
            const char *name = strrchr(path, '/');
            name = name ? name + 1 : path;
            const double at = now() - started;
            if (gFile && gFileBytes < kFileCap) {
                const int n = fprintf(gFile, "%9.3f %s[%d] %.600s\n", at, name, entry->pid, text);
                if (n > 0) gFileBytes += (size_t)n;
                fflush(gFile);
            }
            // console: 25 lines a second; past that only error-like lines, 40 a second at most
            const double t = now();
            if (t - windowStart >= 1.0) {
                if (dropped) printf("FXLOG %9.3f (%u lines not on the console; all in the file)\n", at, dropped);
                windowStart = t; windowLines = 0; dropped = 0;
            }
            const bool important = urgent(text);
            // round 79: prioritize FairPlay, Anisette, AuthKit, TLS/trust, activation, and system-app network errors
            const bool netfp = strstr(text, "FairPlay") || strstr(text, "fairplay") || strstr(text, "Anisette") || strstr(text, "anisette") ||
                               strstr(text, "ADI") || strstr(text, "adi") || strstr(text, "vmm") || strstr(text, "AES") ||
                               strstr(text, "AKAppleID") || strstr(text, "AuthKit") || strstr(text, "grandslam") || strstr(text, "gsa") ||
                               strstr(text, "nsurl") || strstr(text, "CFNetwork") || strstr(text, "nw_") || strstr(text, "NECP") ||
                               strstr(text, "necp") || strstr(text, "TLS") || strstr(text, "SSL") || strstr(text, "trust") ||
                               strstr(text, "keychain") || strstr(text, "Keychain") || strstr(text, "keybag") || strstr(text, "AKS") ||
                               strstr(text, "activation") || strstr(text, "Activation") || strstr(text, "xpc") || strstr(text, "mach") ||
                               strstr(text, "JSCodeExecution") || strstr(text, "PresenterError") || strstr(text, "LoginAndUpdateAccount") ||
                               strstr(text, "Absinthe") || strstr(text, "AppleAccount");
            const bool isWeather = !strcmp(name, "Weather") || !strcmp(name, "weatherd") ||
                                   !strcmp(name, "WeatherWidget") || !strcmp(name, "WeatherKit") || !strcmp(name, "geod");
            const bool noise = strstr(text, "PERF: [") || strstr(text, "MediaSafetyNet");
            if (noise) {free(text); return true;}
            // round 211: the board's own probes (fuxi-gl, fuxi-surftex) and failed service look-ups always reach the console.
            if (strstr(text, "fuxi-gl ") || strstr(text, "fuxi-surftex") || strstr(text, "fuxi-web ") /* round 258 */ || strstr(text, "bootstrap look-up") ||
                strstr(text, "appex record") || strstr(text, "Error launching process") ||
                strstr(text, "fuxi-nm") || strstr(text, "NMV2") || strstr(text, "nmv2") || strstr(text, "NativeAdrenoMetal") || strstr(text, "nm_v2") ||
                (!strcmp(name, "backboardd") && (strstr(text, "Metal") || strstr(text, "metal") || strstr(text, "GPU") || strstr(text, "render")))) {
                printf("FXLOG %9.3f %s[%d] %.600s\n", at, name, entry->pid, text);
                free(text);
                return true;
            }
            if ((isWeather && windowLines < 60) || (netfp && windowLines < 35) || windowLines < 20 || (important && windowLines < 45)) {
                ++windowLines;
                printf("FXLOG %9.3f %s[%d] %.600s\n", at, name, entry->pid, text);
            } else ++dropped;
            free(text);
            return true;
        });
        printf("FXLOG stream %s\n", stream ? "open" : "failed");
        if (!stream) {sleep(3600); return 1;}
        resume(stream);
        for (;;) {
            sleep(60);
            printf("FXLOG status: seen %u kept %u layout %u/%u file %zu bytes\n", seen, kept, layoutA, layoutB, gFileBytes);
        }
    }
}
