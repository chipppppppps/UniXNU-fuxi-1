// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native iOS 27 (24A446) /System/Library/MediaCapture/ISP.mediacapture HAL plugin for Xiaomi 13 (fuxi).
//
// Loaded natively by cameracaptured / CMCapture.framework when the kernel publishes IOKit class
// "AppleCamera" (ProbeCameraDriverService table entry 0: "AppleCamera" ->
// "/System/Library/MediaCapture/ISP.mediacapture" -> "ISPCaptureDeviceCreate").
//
// The hardware has one active raw DMA path shared by the physical sensors.
// Serialize ownership changes with conversion, including still captures.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurfaceRef.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

#include "FuxiCameraFill.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

static void fuxi_cam_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

/* ---- Live SM8550 VFE-Lite0 RAW10 DMA bridge via AppleCamera / FuxiCameraUserClient ---- */
static os_unfair_lock gLiveLock = OS_UNFAIR_LOCK_INIT;
static void *gLiveOwner;
static uint32_t gLiveConn = 0;
static const uint8_t *gLiveRawBuf = NULL;
static size_t gLiveRawSize = 0;
static uint32_t gLiveSensor = 0xffffffffu, gLiveMode = 0xffffffffu;
static uint32_t gLiveW = 2104u, gLiveH = 1560u, gLiveStride = 2640u;
typedef int (*fn_live_call_t)(uint32_t, uint32_t, const uint64_t *, uint32_t, uint64_t *, uint32_t *);
static fn_live_call_t gLiveCall = NULL;
static unsigned gCamCreates, gCamStarts, gCamFills;
static void fuxi_capture_diagnostic(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int delay = 15; delay <= 300; delay += 15) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                fuxi_cam_log("capture probe t=%d created=%u starts=%u fills=%u",
                    delay, __atomic_load_n(&gCamCreates, __ATOMIC_RELAXED),
                    __atomic_load_n(&gCamStarts, __ATOMIC_RELAXED),
                    __atomic_load_n(&gCamFills, __ATOMIC_RELAXED));
            });
        }
    });
}

static void fuxi_live_ensure_started(uint32_t sensorId, uint32_t modeId) {
    if (gLiveRawBuf && gLiveSensor == sensorId && gLiveMode == modeId) return;
    if (!gLiveConn) {
        void *h = RTLD_DEFAULT;
        if (!dlsym(h, "IOServiceOpen")) {
            h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
            if (!h) h = dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY);
            if (!h) { fuxi_cam_log("live: missing IOKit"); return; }
        }
        typedef CFMutableDictionaryRef (*fn_match)(const char *);
        typedef uint32_t (*fn_getsvc)(uint32_t, CFDictionaryRef);
        typedef int (*fn_open)(uint32_t, uint32_t, uint32_t, uint32_t *);
        typedef int (*fn_map)(uint32_t, uint32_t, uint32_t, uintptr_t *, size_t *, uint32_t);
        fn_match pMatch = (fn_match)dlsym(h, "IOServiceMatching");
        fn_getsvc pGet = (fn_getsvc)dlsym(h, "IOServiceGetMatchingService");
        fn_open pOpen = (fn_open)dlsym(h, "IOServiceOpen");
        fn_map pMap = (fn_map)dlsym(h, "IOConnectMapMemory");
        gLiveCall = (fn_live_call_t)dlsym(h, "IOConnectCallScalarMethod");
        if (!pMatch || !pGet || !pOpen || !pMap || !gLiveCall) { fuxi_cam_log("live: symbols"); return; }
        uint32_t svc = pGet(0, pMatch("AppleCamera"));
        if (!svc) { fuxi_cam_log("live: no AppleCamera"); return; }
        uint32_t conn = 0;
        int err = pOpen(svc, mach_task_self(), 0, &conn);
        if (err || !conn) { fuxi_cam_log("live: open %x", err); return; }
        uintptr_t addr = 0;
        size_t sz = 0;
        err = pMap(conn, 0, mach_task_self(), &addr, &sz, 1 /* kIOMapAnywhere */);
        if (err || !addr || sz < 2640u * 1560u) { fuxi_cam_log("live: map %x size %zu", err, sz); return; }
        gLiveConn = conn;
        gLiveRawBuf = (const uint8_t *)addr;
        gLiveRawSize = sz;
    }
    if (!gLiveConn || !gLiveCall) return;
    gLiveSensor = gLiveMode = UINT32_MAX;
    uint64_t inArgs[2] = {sensorId, modeId};
    uint64_t outArgs[3] = {0, 0, 0};
    uint32_t outCnt = 3;
    int err = gLiveCall(gLiveConn, 0, inArgs, 2, outArgs, &outCnt);
    if (err) { fuxi_cam_log("live: start s=%u m=%u err=%x", sensorId, modeId, err); return; }
    if (outCnt != 3 || outArgs[0] < 640 || outArgs[0] > 8192 ||
        outArgs[1] < 480 || outArgs[1] > 6144 || (outArgs[0] & 3) || (outArgs[1] & 1) ||
        outArgs[2] < outArgs[0]*5/4 || outArgs[2] > gLiveRawSize/outArgs[1]) {
        fuxi_cam_log("invalid DMA geometry sensor=%u mode=%u",sensorId,modeId);
        gLiveCall(gLiveConn,1,NULL,0,NULL,NULL);
        return;
    }
    gLiveW=(uint32_t)outArgs[0];
    gLiveH=(uint32_t)outArgs[1];
    gLiveStride=(uint32_t)outArgs[2];
    gLiveSensor = sensorId;
    gLiveMode = modeId;
    Class pc=objc_getClass("BWPixelBufferPool");
    unsigned methodCount=0;
    Method *list=class_copyMethodList(pc,&methodCount);
    fuxi_cam_log("POOLTRACE class=%p count=%u",pc,methodCount);
    for(unsigned j=0;j<methodCount;j++){
        const char *key=sel_getName(method_getName(list[j]));
        if(strstr(key,"Buffer")||strstr(key,"Pool")||strstr(key,"Format"))
            fuxi_cam_log("POOLTRACE method=%s sig=%s",key,method_getTypeEncoding(list[j]));
    }
    free(list);
    Method m=class_getInstanceMethod(objc_getClass("BWPixelBufferPool"),sel_registerName("newPixelBuffer"));
    fuxi_cam_log("POOLTRACE active sig=%s",m?method_getTypeEncoding(m):"absent");
    fuxi_cam_log("live-dma: sensor=%u mode=%u %ux%u stride=%u buf=%p sz=%zu",
                 sensorId, modeId, gLiveW, gLiveH, gLiveStride, gLiveRawBuf, gLiveRawSize);
}

static inline uint8_t fuxi_raw10_8(const uint8_t *src, uint32_t x, uint32_t y) {
    return src[(size_t)y * (size_t)gLiveStride + ((size_t)(x >> 2) * 5u) + (x & 3u)];
}
static inline uint8_t fuxi_clamp8(int v) { return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v)); }

static inline uint8_t fuxi_gamma8(int v) {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    // floor(sqrt(255*v)), identical to the previous integer square root.
    static const uint8_t gamma[256] = {
        0, 15, 22, 27, 31, 35, 39, 42, 45, 47, 50, 52, 55, 57, 59, 61,
        63, 65, 67, 69, 71, 73, 74, 76, 78, 79, 81, 82, 84, 85, 87, 88,
        90, 91, 93, 94, 95, 97, 98, 99, 100, 102, 103, 104, 105, 107, 108, 109,
        110, 111, 112, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126,
        127, 128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 141,
        142, 143, 144, 145, 146, 147, 148, 148, 149, 150, 151, 152, 153, 153, 154, 155,
        156, 157, 158, 158, 159, 160, 161, 162, 162, 163, 164, 165, 165, 166, 167, 168,
        168, 169, 170, 171, 171, 172, 173, 174, 174, 175, 176, 177, 177, 178, 179, 179,
        180, 181, 182, 182, 183, 184, 184, 185, 186, 186, 187, 188, 188, 189, 190, 190,
        191, 192, 192, 193, 194, 194, 195, 196, 196, 197, 198, 198, 199, 200, 200, 201,
        201, 202, 203, 203, 204, 205, 205, 206, 206, 207, 208, 208, 209, 210, 210, 211,
        211, 212, 213, 213, 214, 214, 215, 216, 216, 217, 217, 218, 218, 219, 220, 220,
        221, 221, 222, 222, 223, 224, 224, 225, 225, 226, 226, 227, 228, 228, 229, 229,
        230, 230, 231, 231, 232, 233, 233, 234, 234, 235, 235, 236, 236, 237, 237, 238,
        238, 239, 240, 240, 241, 241, 242, 242, 243, 243, 244, 244, 245, 245, 246, 246,
        247, 247, 248, 248, 249, 249, 250, 250, 251, 251, 252, 252, 253, 253, 254, 255,
    };
    return gamma[v];
}

// Work in Bayer cells so the crop never changes channel phase.
typedef struct { uint32_t x, y, width, height; } FuxiCrop;
static FuxiCrop fuxi_center_crop(uint32_t w, uint32_t h) {
    uint32_t cols = gLiveW / 2, rows = gLiveH / 2;
    uint32_t cw = cols, ch = rows;
    if ((uint64_t)cols*h > (uint64_t)rows*w) cw = (uint64_t)rows*w/h;
    else ch = (uint64_t)cols*h/w;
    return (FuxiCrop){(cols-cw)/2, (rows-ch)/2, cw, ch};
}

// Reverse both cell axes together, preserving the four RAW10 phases.
static inline uint32_t fuxi_cell509(uint32_t start,uint32_t span,uint32_t pos,uint32_t size) {
    uint32_t i=(uint64_t)pos*span/size;
    return (start+((gLiveSensor==1 || gLiveSensor==2) ? i : span-1-i))*2;
}
typedef struct { int b,g,r; } FuxiRGB509;
static inline FuxiRGB509 fuxi_rgb509(int a,int c,int d,int e) {
    bool diag=gLiveSensor==3 || (gLiveSensor==2 && gLiveMode==0);
    int b=(diag?c:a)-16, g=((diag?a+e:c+d)>>1)-16, r=(diag?d:e)-16;
    // Q4 gains from unsaturated grid samples, black level 16.
    static const int gain[4][3]={{58,32,62},{128,96,128},{52,32,56},{39,24,40}};
    const int *k=gain[gLiveSensor<4?gLiveSensor:0];
    return (FuxiRGB509){fuxi_gamma8(b*k[0]/16),fuxi_gamma8(g*k[1]/16),fuxi_gamma8(r*k[2]/16)};
}

static void fuxi_live_fill_nv12(uint8_t *yPlane, size_t yStride, uint8_t *uvPlane, size_t uvStride,
                                uint32_t w, uint32_t h) {
    const uint8_t *src = gLiveRawBuf;
    const uint32_t sw = gLiveW, sh = gLiveH;
    static uint32_t sLiveLog = 0;
    uint32_t n = __atomic_fetch_add(&sLiveLog, 1u, __ATOMIC_RELAXED);
    if (n < 10u || (n % 15u) == 0u) {
        uint32_t hash = 2166136261u, sums[4] = {0}, quad[4] = {0}, lo = 255, hi = 0;
        for (unsigned j = 0; j < 32; ++j)
            for (unsigned i = 0; i < 32; ++i)
                for (unsigned k = 0; k < 4; ++k) {
                    unsigned x = ((2*i+1)*sw/64 & ~1u) + (k&1);
                    unsigned y = ((2*j+1)*sh/64 & ~1u) + (k>>1);
                    unsigned v = fuxi_raw10_8(src,x,y);
                    hash = (hash ^ v) * 16777619u;
                    sums[k] += v;
                    if (k == 1 || k == 2) {
                        quad[(j/16)*2+i/16] += v;
                        if (v < lo) lo = v;
                        if (v > hi) hi = v;
                    }
                }
        fuxi_cam_log("raw-green #%u s=%u q=%u/%u/%u/%u range=%u..%u ticks=%llu",
                     n,gLiveSensor,quad[0]/512,quad[1]/512,quad[2]/512,quad[3]/512,
                     lo,hi,(unsigned long long)mach_absolute_time());
        fuxi_cam_log("raw-grid #%u sensor=%u hash=%08x means=%u/%u/%u/%u", n,gLiveSensor,
                     hash,sums[0]/1024,sums[1]/1024,sums[2]/1024,sums[3]/1024);
    }
    if (n < 5u || (n % 30u) == 0u) {
        fuxi_cam_log("live-nv12 #%u s=%u %ux%u->%ux%u w0=0x%08x wmid=0x%08x",
                     n, gLiveSensor, sw, sh, w, h,
                     *(const uint32_t *)src, *(const uint32_t *)(src + (size_t)(sh/2)*gLiveStride));
    }
    const FuxiCrop crop = fuxi_center_crop(w,h);
    const uint32_t step = (w > 2000u && !((w|h)&3u) && w >= 2u*sw) ? 4u : 2u;
    for (uint32_t oy = 0; oy + step <= h; oy += step) {
        uint32_t sy = fuxi_cell509(crop.y,crop.height,oy,h);
        uint8_t *y0 = yPlane + (size_t)oy * yStride;
        uint8_t *uv0 = uvPlane + (size_t)(oy >> 1) * uvStride;
        for (uint32_t ox = 0; ox + step <= w; ox += step) {
            uint32_t sx = fuxi_cell509(crop.x,crop.width,ox,w);
            const int a = fuxi_raw10_8(src,sx,sy), c = fuxi_raw10_8(src,sx+1,sy);
            const int d = fuxi_raw10_8(src,sx,sy+1), e = fuxi_raw10_8(src,sx+1,sy+1);
            FuxiRGB509 rgb=fuxi_rgb509(a,c,d,e);
            int b=rgb.b,g=rgb.g,r=rgb.r;
            uint8_t yv = fuxi_clamp8((77 * r + 150 * g + 29 * b) >> 8);
            uint8_t u8 = fuxi_clamp8(((-43 * r - 85 * g + 128 * b) >> 8) + 128);
            uint8_t v8 = fuxi_clamp8(((128 * r - 107 * g - 21 * b) >> 8) + 128);
            if (step == 4u) {
                uint32_t y4 = (uint32_t)yv * 0x01010101u;
                *(uint32_t *)(y0 + ox) = y4;
                *(uint32_t *)(y0 + yStride + ox) = y4;
                *(uint32_t *)(y0 + 2 * yStride + ox) = y4;
                *(uint32_t *)(y0 + 3 * yStride + ox) = y4;
                uint32_t uv4 = (uint32_t)u8 | ((uint32_t)v8 << 8) | ((uint32_t)u8 << 16) | ((uint32_t)v8 << 24);
                *(uint32_t *)(uv0 + ox) = uv4;
                *(uint32_t *)(uv0 + uvStride + ox) = uv4;
            } else {
                y0[ox] = yv; y0[ox + 1] = yv;
                y0[yStride + ox] = yv; y0[yStride + ox + 1] = yv;
                uv0[ox] = u8; uv0[ox + 1] = v8;
            }
        }
    }
}

static void fuxi_live_fill_nv12_10bit(uint8_t *yPlane, size_t yStride, uint8_t *uvPlane, size_t uvStride,
                                      uint32_t w, uint32_t h) {
    const uint8_t *src = gLiveRawBuf;
    const FuxiCrop crop = fuxi_center_crop(w,h);
    uint32_t offsets[4096];
    uint32_t *map=w<=4096 ? offsets : malloc(sizeof(uint32_t)*w);
    if(!map) return;
    for(uint32_t x=0;x<w;++x){
        uint32_t sx=fuxi_cell509(crop.x,crop.width,x,w);
        map[x]=(sx>>2)*5u+(sx&3u);
    }
    dispatch_apply(4,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t part){
    for (uint32_t oy = h*part/4; oy < h*(part+1)/4; ++oy) {
        uint32_t sy = fuxi_cell509(crop.y,crop.height,oy,h);
        uint16_t *yRow = (uint16_t *)(yPlane + (size_t)oy * yStride);
        uint16_t *uvRow = (oy & 1u) == 0 ? (uint16_t *)(uvPlane + (size_t)(oy >> 1) * uvStride) : NULL;
        for (uint32_t ox = 0; ox < w; ++ox) {
            size_t offset=map[ox];
            const uint8_t *top=src+(size_t)sy*gLiveStride+offset;
            const uint8_t *bottom=top+gLiveStride;
            FuxiRGB509 rgb=fuxi_rgb509(top[0],top[1],bottom[0],bottom[1]);
            int b=rgb.b,g=rgb.g,r=rgb.r;
            uint16_t y8 = fuxi_clamp8((77 * r + 150 * g + 29 * b) >> 8);
            yRow[ox] = (uint16_t)(y8 << 8);
            if (uvRow && (ox & 1u) == 0) {
                uvRow[ox]     = (uint16_t)(fuxi_clamp8(((-43 * r - 85 * g + 128 * b) >> 8) + 128) << 8);
                uvRow[ox + 1] = (uint16_t)(fuxi_clamp8(((128 * r - 107 * g - 21 * b) >> 8) + 128) << 8);
            }
        }
    }
    });
    if(map!=offsets) free(map);
}

static void fuxi_live_fill_bgra(uint8_t *base, size_t stride, uint32_t w, uint32_t h) {
    const uint8_t *src = gLiveRawBuf;
    const FuxiCrop crop = fuxi_center_crop(w,h);
    for (uint32_t oy = 0; oy < h; ++oy) {
        uint32_t sy = fuxi_cell509(crop.y,crop.height,oy,h);
        uint8_t *row = base + (size_t)oy * stride;
        for (uint32_t ox = 0; ox < w; ++ox) {
            uint32_t sx = fuxi_cell509(crop.x,crop.width,ox,w);
            FuxiRGB509 rgb=fuxi_rgb509(fuxi_raw10_8(src,sx,sy),fuxi_raw10_8(src,sx+1,sy),fuxi_raw10_8(src,sx,sy+1),fuxi_raw10_8(src,sx+1,sy+1));
            int b=rgb.b,g=rgb.g,r=rgb.r;
            row[ox * 4 + 0] = fuxi_clamp8(b);
            row[ox * 4 + 1] = fuxi_clamp8(g);
            row[ox * 4 + 2] = fuxi_clamp8(r);
            row[ox * 4 + 3] = 255;
        }
    }
}

#if __has_feature(ptrauth_calls)
#define FUXI_PA_DATA(disc) __ptrauth(ptrauth_key_process_independent_data, 1, disc)
#define FUXI_PA_FUNC(disc) __ptrauth(ptrauth_key_function_pointer, 1, disc)
#else
#define FUXI_PA_DATA(disc)
#define FUXI_PA_FUNC(disc)
#endif

/* ============================================================================
 * Exact iOS 27.0.1 (24A446) CoreMedia / CMCaptureDevice vtable ABI
 * Verified via zword disassembly of CoreMedia.framework & CMCapture.framework:
 *   CMBaseVTable.baseClass       : DA, addrDiv=1, disc=0xb911
 *   CMBaseClass.invalidate (+18) : IA, addrDiv=1, disc=0x3af8
 *   CMBaseClass.finalize   (+20) : IA, addrDiv=1, disc=0x5680
 *   CMBaseClass.copyDebug  (+28) : IA, addrDiv=1, disc=0xf18e
 *   CMBaseClass.copyProp   (+30) : IA, addrDiv=1, disc=0x9725
 *   CMBaseClass.setProp    (+38) : IA, addrDiv=1, disc=0x2724
 *   FigCaptureDeviceVTable       : DA, addrDiv=1, disc=0xe0cc
 *     +0x08 copySyncGroup        : IA, addrDiv=1, disc=0x14b9
 *     +0x10 requestControl       : IA, addrDiv=1, disc=0x0d64
 *     +0x18 relinquishControl    : IA, addrDiv=1, disc=0x8abf
 *   FigCaptureStreamVTable       : DA, addrDiv=1, disc=0x49c6
 *     +0x08 start                : IA, addrDiv=1, disc=0x0d9f
 *     +0x10 stop                 : IA, addrDiv=1, disc=0x82f5
 *     +0x18 v2AddAttachments     : IA, addrDiv=1, disc=0xd980
 *     +0x20 v3Prepare            : IA, addrDiv=1, disc=0x1c5f
 * ============================================================================ */

typedef CFTypeRef FuxiBaseObjectRef;

typedef struct {
    uint64_t version;
    size_t derivedStorageSize;
    void *reserved;
    void (* FUXI_PA_FUNC(0x3af8) invalidate)(FuxiBaseObjectRef obj);
    void (* FUXI_PA_FUNC(0x5680) finalize)(FuxiBaseObjectRef obj);
    CFStringRef (* FUXI_PA_FUNC(0xf18e) copyDebugDescription)(FuxiBaseObjectRef obj);
    OSStatus (* FUXI_PA_FUNC(0x9725) copyProperty)(FuxiBaseObjectRef obj, CFStringRef key, CFAllocatorRef alloc, void *valueOut);
    OSStatus (* FUXI_PA_FUNC(0x2724) setProperty)(FuxiBaseObjectRef obj, CFStringRef key, CFTypeRef value);
} FuxiCMBaseClass;

typedef struct {
    uint64_t version;
    OSStatus (* FUXI_PA_FUNC(0x14b9) copySynchronizedStreamsGroupForStreams)(FuxiBaseObjectRef dev, CFArrayRef streams, CFTypeRef *groupOut);
    OSStatus (* FUXI_PA_FUNC(0x0d64) requestControlOfStreams)(FuxiBaseObjectRef dev, CFArrayRef streams, CFDictionaryRef options);
    OSStatus (* FUXI_PA_FUNC(0x8abf) relinquishControlOfStreams)(FuxiBaseObjectRef dev, CFArrayRef streams, CFDictionaryRef options);
} FuxiFigCaptureDeviceClass;

typedef struct {
    uint64_t version;
    const FuxiCMBaseClass * FUXI_PA_DATA(0xb911) baseClass;
    const FuxiFigCaptureDeviceClass * FUXI_PA_DATA(0xe0cc) device;
} FuxiFigCaptureDeviceVTable;

typedef struct {
    uint64_t version;
    OSStatus (* FUXI_PA_FUNC(0x0d9f) start)(FuxiBaseObjectRef stream);
    OSStatus (* FUXI_PA_FUNC(0x82f5) stop)(FuxiBaseObjectRef stream);
    OSStatus (* FUXI_PA_FUNC(0xd980) addAttachments)(FuxiBaseObjectRef stream, CMSampleBufferRef sampleBuffer, CFDictionaryRef options);
    OSStatus (* FUXI_PA_FUNC(0x1c5f) v3Noop)(FuxiBaseObjectRef stream);
} FuxiFigCaptureStreamClass;

typedef struct {
    uint64_t version;
    const FuxiCMBaseClass * FUXI_PA_DATA(0xb911) baseClass;
    const FuxiFigCaptureStreamClass * FUXI_PA_DATA(0x49c6) stream;
} FuxiFigCaptureStreamVTable;

/* Exact block signatures verified from CMCapture.framework block descriptors:
 *   PixelBufferHandler: v40@?0^{__CVBuffer=}8{?=qiIq}16
 *   SampleBufferHandler: v16@?0^{opaqueCMSampleBuffer=}8 */
typedef void (^FuxiPixelBufferHandler)(CVPixelBufferRef pixelBuffer, CMTime pts);
typedef void (^FuxiSampleBufferHandler)(CMSampleBufferRef sampleBuffer);

enum {
    kFuxiErrNotSupported = -12782, /* kFigBaseObjectError_PropertyNotSupported */
    kFuxiErrParam        = -12780, /* kFigBaseObjectError_ParamErr */
    kFuxiErrInvalidated  = -12785, /* kFigBaseObjectError_Invalidated */
};

/* ============================================================================
 * Runtime CoreMedia / CMCaptureDevice symbol bridge
 * ============================================================================ */
typedef OSStatus (*fn_CMDerivedObjectCreate)(CFAllocatorRef, const void *, CFTypeID, CFTypeRef *);
typedef void *(*fn_CMBaseObjectGetDerivedStorage)(CFTypeRef);
typedef CFTypeRef (*fn_CMNotificationCenterGetDefaultLocalCenter)(void);
typedef OSStatus (*fn_CMNotificationCenterPostNotification)(CFTypeRef, CFStringRef, const void *, CFDictionaryRef);
typedef CFTypeID (*fn_GetClassID)(void);

static fn_CMDerivedObjectCreate gCMDerivedObjectCreate;
static fn_CMBaseObjectGetDerivedStorage gCMBaseObjectGetDerivedStorage;
static fn_CMNotificationCenterGetDefaultLocalCenter gCMNotifCenter;
static fn_CMNotificationCenterPostNotification gCMNotifPost;
static fn_GetClassID gDeviceClassID;
static fn_GetClassID gStreamClassID;

static os_log_t gLog;
static os_unfair_lock gUnknownKeyLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *gLoggedUnknownKeys;

static void fuxi_cam_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void fuxi_cam_log(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (gLog) {
        os_log_error(gLog, "[fuxi-camera-hal] %{public}s", buf);
    }
}

static void fuxi_log_unknown_prop(const char *who, const char *op, CFStringRef key) {
    if (!key) return;
    NSString *tag = [NSString stringWithFormat:@"%s.%s.%@", who, op, (__bridge NSString *)key];
    bool first = false;
    os_unfair_lock_lock(&gUnknownKeyLock);
    if (!gLoggedUnknownKeys) {
        gLoggedUnknownKeys = [NSMutableSet set];
    }
    if (![gLoggedUnknownKeys containsObject:tag]) {
        [gLoggedUnknownKeys addObject:tag];
        first = true;
    }
    os_unfair_lock_unlock(&gUnknownKeyLock);
    if (first) {
        fuxi_cam_log("%s %s unhandled key=%s", who, op, ((__bridge NSString *)key).UTF8String ?: "?");
    }
}

static bool fuxi_resolve_symbols(void) {
    static dispatch_once_t once;
    static bool ok = false;
    dispatch_once(&once, ^{
        gLog = os_log_create("org.unixnu.fuxi.camera", "isp");
        void *cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", RTLD_LAZY | RTLD_LOCAL);
        void *cd = dlopen("/System/Library/PrivateFrameworks/CMCaptureDevice.framework/CMCaptureDevice", RTLD_LAZY | RTLD_LOCAL);
        gCMDerivedObjectCreate = (fn_CMDerivedObjectCreate)dlsym(cm ? cm : RTLD_DEFAULT, "CMDerivedObjectCreate");
        gCMBaseObjectGetDerivedStorage = (fn_CMBaseObjectGetDerivedStorage)dlsym(cm ? cm : RTLD_DEFAULT, "CMBaseObjectGetDerivedStorage");
        gCMNotifCenter = (fn_CMNotificationCenterGetDefaultLocalCenter)dlsym(cm ? cm : RTLD_DEFAULT, "CMNotificationCenterGetDefaultLocalCenter");
        gCMNotifPost = (fn_CMNotificationCenterPostNotification)dlsym(cm ? cm : RTLD_DEFAULT, "CMNotificationCenterPostNotification");
        gDeviceClassID = (fn_GetClassID)dlsym(cd ? cd : RTLD_DEFAULT, "FigCaptureDeviceGetClassID");
        gStreamClassID = (fn_GetClassID)dlsym(cd ? cd : RTLD_DEFAULT, "FigCaptureStreamGetClassID");
        ok = (gCMDerivedObjectCreate && gCMBaseObjectGetDerivedStorage && gDeviceClassID && gStreamClassID);
        fuxi_cam_log("resolve_symbols ok=%d cm=%d cd=%d create=%d storage=%d devID=%d strmID=%d",
                     ok ? 1 : 0, cm != NULL, cd != NULL,
                     gCMDerivedObjectCreate != NULL, gCMBaseObjectGetDerivedStorage != NULL,
                     gDeviceClassID != NULL, gStreamClassID != NULL);
    });
    return ok;
}

static NSDictionary *fuxi_prop_desc(NSString *type, NSString *rw) {
    return @{ @"PropertyType": type, @"ReadWriteStatus": rw };
}

/* ============================================================================
 * FigCaptureStream implementation (Front = pure white, Back = pure black)
 * ============================================================================ */
#define FUXI_FILLED_CACHE_CAP 16u

typedef struct {
    uint32_t surfaceID;
    uint32_t surfaceSeed;
    OSType fmt;
    uint32_t w;
    uint32_t h;
    bool isFront;
} FuxiFilledSurfaceEntry;

typedef struct {
    FuxiBaseObjectRef selfRef; /* unretained back-pointer */
    os_unfair_lock lock;
    bool isFront;
    bool isUltra;
    bool teleActive;
    bool invalidated;
    bool running;
    int32_t formatIndex;
    double minFps;
    double maxFps;
    double maxAllowedFps;
    bool recordingInProgress;
    bool multiOutputEnabled;
    uint64_t framesSent;
    uint64_t startFramesSent;
    uint64_t attempts506, ok506, poolDrops;
    uint64_t noPoolDrops;
    uint64_t fillCacheHits;
    FuxiFilledSurfaceEntry filledCache[FUXI_FILLED_CACHE_CAP];
    uint32_t filledCacheCount;
    uint32_t filledCacheCursor;
    CFTypeRef portType;          /* CFStringRef */
    CFTypeRef supportedProps;    /* CFDictionaryRef */
    CFTypeRef supportedFormats;  /* CFArrayRef */
    CFTypeRef moduleInfo;        /* CFDictionaryRef */
    CFTypeRef outputsEnabled;    /* CFDictionaryRef */
    CFTypeRef outputConfigs;     /* CFDictionaryRef */
    CFTypeRef outputHandlers;    /* CFDictionaryRef */
    CFTypeRef bufferPools;       /* CFDictionaryRef */
    CFTypeRef stillBufferQueue;  /* CMBufferQueueRef / CFTypeRef */
    CFTypeRef extraProps;        /* CFMutableDictionaryRef */
    void *queue;                 /* retained dispatch_queue_t via CFBridgingRetain */
    void *timer;                 /* retained dispatch_source_t via CFBridgingRetain */
} FuxiStreamStorage;

static void fuxi_retime_locked(FuxiStreamStorage *st) {
    if (!st->running || !st->timer) return;
    double rate = MIN(st->maxFps, st->maxAllowedFps);
    if (st->isFront && rate > 30) rate = 30;
    uint64_t ns = (uint64_t)(1000000000.0 / rate);
    dispatch_source_set_timer((__bridge dispatch_source_t)st->timer,
                              dispatch_time(DISPATCH_TIME_NOW, ns), ns, ns/10);
}


typedef struct {
    int32_t sensorW;
    int32_t sensorH;
    int32_t fesW;       /* 0 if FES=false */
    int32_t fesH;       /* 0 if FES=false */
    int32_t maxFps;     /* exact VideoMaxFrameRate matched by csu_resolveFormatIndexForNamedStreamFormat */
    uint8_t binned;
    uint8_t sifr;
    uint8_t sifrBin;    /* 1, 2, or 4 when sifr=1 */
    uint8_t afSystem;   /* 2 = phase detection AF (matches both AutoFocusSystem=2 and omitted) */
} FuxiStreamFormatSpec;

/* Exact V57 (iPhone 17, 24A446) FigCaptureStreamFormats from CMCapture.framework/V57/AVCaptureSession.plist
 * (Back Camera -> PortTypeBack) and FrontUltraWideCamera + FrontVirtualCamera DeviceInfoBase.plist
 * (PortTypeFrontSuperWide). Every field matches CMCapture!csu_resolveFormatIndexForNamedStreamFormat. */
static const FuxiStreamFormatSpec kFuxiBackFormats[] = {
    /* Photo */                      { 4224, 3024,    0,    0,  60, 0, 1, 1, 2 },
    /* Video-30 */                   { 4224, 2640,    0,    0,  30, 0, 1, 2, 2 },
    /* Video-60 */                   { 4224, 2640,    0,    0,  60, 0, 1, 2, 2 },
    /* Video-FullSensor-FES-30 */    { 4224, 3024, 2464, 1764,  30, 0, 1, 2, 2 },
    /* Video-FullSensor-FES-60 / 4:3 Med */ { 4224, 3024, 2464, 1764,  60, 0, 1, 2, 2 },
    /* Video-4by3-Low-Resolution */  { 4224, 3024, 1440, 1080,  60, 0, 1, 2, 2 },
    /* Video-120 */                  { 4224, 2376, 2304, 1296, 120, 0, 0, 0, 2 },
    /* Video-Binned-60 */            { 2112, 1512,    0,    0,  60, 1, 1, 2, 2 },
    /* Video-Binned-FES-60 */        { 2112, 1512, 1440, 1080,  60, 1, 1, 2, 2 },
    /* Video-16by9-Binned-60 */      { 2112, 1188,    0,    0,  60, 1, 1, 2, 2 },
    /* Video-16by9-Binned-FES-60 */  { 2112, 1188, 1536,  864,  60, 1, 1, 2, 2 },
    /* Video-Binned-240 */           { 2112, 1192,    0,    0, 240, 1, 0, 0, 2 },
    /* Video-Binned-FES-240 */       { 2112, 1192, 1536,  864, 240, 1, 0, 0, 2 },
};

static const FuxiStreamFormatSpec kFuxiFrontFormats[] = {
    /* FrontUltraWideCamera formats */
    /* Photo */                      { 4896, 4896, 4608, 4608,  30, 0, 1, 1, 2 },
    /* Video-10x16-30 / Video-30 */  { 4896, 4896, 4608, 4608,  30, 0, 1, 2, 2 },
    /* Video-16x10-60 */             { 4896, 4896, 4608, 4608,  60, 0, 0, 0, 2 },
    /* Video-10x16-60 */             { 3072, 4896, 2880, 4608,  60, 0, 0, 0, 2 },
    /* Video-10x16-FES-30 / 3:4 Med */ { 4896, 4896, 2496, 2496,  30, 0, 1, 2, 2 },
    /* Video-16x10-FES-60 */         { 4896, 4896, 2496, 2496,  60, 0, 0, 0, 2 },
    /* Video-10x16-FES-60 */         { 3072, 4896, 1560, 2496,  60, 0, 0, 0, 2 },
    /* Video-3by4-Low-Resolution */  { 4896, 4896, 1224, 1224,  60, 0, 0, 0, 2 },
    /* Video-Binned-30 */            { 2448, 2448, 2448, 2448,  30, 1, 1, 2, 2 },
    /* Video-Binned-SIFRDoubleBinned */ { 2448, 2448, 2448, 2448,  30, 1, 1, 4, 2 },
    /* Video-16x9-Binned-30 / 1by1 */ { 2448, 2448,    0,    0,  30, 1, 1, 2, 2 },
    /* Video-16x9-Binned-FES-30 */   { 2448, 2448, 1664, 1664,  30, 1, 1, 2, 2 },
    /* Video-16x9-Binned-120 */      { 2448, 1392,    0,    0, 120, 1, 0, 0, 2 },
    /* Video-9x16-Binned-120 */      { 1392, 2448,    0,    0, 120, 1, 0, 0, 2 },
    /* FrontVirtualCamera formats (also backed by PortTypeFrontSuperWide) */
    /* Photo / Photo-3088x2316 */    { 4896, 4896, 4032, 4032,  30, 0, 1, 1, 2 },
    /* Video-30 */                   { 4896, 4896, 4032, 4032,  30, 0, 1, 2, 2 },
    /* Video-FullSensor-FES-30 / 4:3 Med */ { 4896, 4896, 2112, 2112,  30, 0, 1, 2, 2 },
    /* Video-60 */                   { 3072, 4896, 2520, 4032,  60, 0, 0, 0, 2 },
    /* Video-FES-60 */               { 3072, 4896, 1320, 2112,  60, 0, 0, 0, 2 },
    /* Video-4by3-Low-Resolution */  { 3680, 4896,  852, 1136,  60, 0, 0, 0, 2 },
    /* Video-4by3-Binned-60 */       { 1840, 2448,    0,    0,  60, 1, 1, 2, 2 },
    /* Video-4by3-Binned-FES-60 */   { 1840, 2448, 1080, 1440,  60, 1, 1, 2, 2 },
    /* Video-Binned-FES-120 */       { 1392, 2448,  864, 1536, 120, 1, 0, 0, 2 },
    /* Video-Binned-FES-SIFR-60 */   { 1392, 2448,  864, 1536,  60, 1, 1, 2, 2 },
    /* Video-Binned-SIFR-60 */       { 1392, 2448,    0,    0,  60, 1, 1, 2, 2 },
};

static NSDictionary *fuxi_make_format_entry(const FuxiStreamFormatSpec *spec, bool isFront) {
    const int32_t outW = (spec->fesW > 0) ? spec->fesW : spec->sensorW;
    const int32_t outH = (spec->fesH > 0) ? spec->fesH : spec->sensorH;
    CMVideoFormatDescriptionRef desc = NULL;
    OSStatus err = CMVideoFormatDescriptionCreate(kCFAllocatorDefault, FUXI_PIXFMT_420F, outW, outH, NULL, &desc);
    if (err != noErr || !desc) return nil;

    NSArray<NSNumber *> *videoPixfmts = @[
        @(FUXI_PIXFMT_420F),
        @(FUXI_PIXFMT_420V),
        @(FUXI_PIXFMT_BGRA),
    ];
    if (!isFront && spec != kFuxiBackFormats && spec->maxFps <= 60)
        videoPixfmts = [videoPixfmts arrayByAddingObject:@(FUXI_PIXFMT_X420)];
    NSArray<NSNumber *> *rawPixfmts = @[
        @(FUXI_PIXFMT_BXC8),
        @(FUXI_PIXFMT_BGG4),
        @(FUXI_PIXFMT_RGG4),
        @(FUXI_PIXFMT_GRB4),
        @(FUXI_PIXFMT_GBR4),
        @(FUXI_PIXFMT_BP10),
        @(FUXI_PIXFMT_BP12),
        @(FUXI_PIXFMT_BP14),
        @(FUXI_PIXFMT_RGGB),
    ];
    NSDictionary *outCaps = @{
        @"NativeWidth": @(outW),
        @"NativeHeight": @(outH),
        @"NativeWidthPostGeometricDistortionCorrection": @(outW),
        @"NativeHeightPostGeometricDistortionCorrection": @(outH),
        @"OutputWidthMinimum": @160,
        @"OutputWidthMaximum": @(outW),
        @"OutputHeightMinimum": @120,
        @"OutputHeightMaximum": @(outH),
        @"MaxOutputDimensions": @{
            @"Width": @(outW),
            @"Height": @(outH),
            @"width": @(outW),
            @"height": @(outH),
        },
        @"MinScaleFactor": @1.0,
        @"MaxScaleFactor": @16.0,
        @"MaxDownscaleFactor": @16.0,
        @"SupportedPixelFormats": videoPixfmts,
        @"StabilizationSupported": @NO,
        @"GeometricDistortionCorrectionSupported": @NO,
        @"StyleEngineSupported": @NO,
        @"CompressedStillImageCaptureSupported": @YES,
        @"FaceTrackingSupported": @YES,
        @"StreamingForegroundSegmentationSupported": @YES,
        @"VisionDataConfigurationSupported": @YES,
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };
    NSMutableDictionary *rawCapsMut = [outCaps mutableCopy];
    rawCapsMut[@"SupportedPixelFormats"] = rawPixfmts;
    NSDictionary *rawCaps = [rawCapsMut copy];
    /* Metadata sub-capabilities verified from CMCapture!BWMultiStreamCameraSourceNode:
     *   - line 5313/5318/5335: SupportedOutputs[@"Metadata"][@"LightSourceMask" / @"KeypointDescriptorData" / semanticMaskType]
     *   - line 8656: SupportedOutputs[@"Metadata"][@"LTMThumbnail"][@"PostLTMThumbnailSupported" / @"MaxOutputDimensions" (lowercase width/height)] */
    NSDictionary *maskCaps = @{
        @"Supported": @YES,
        @"MaxOutputDimensions": @{ @"width": @1024, @"height": @1024, @"Width": @1024, @"Height": @1024 },
        @"SupportedPixelFormats": @[ @(FUXI_PIXFMT_L008), @(FUXI_PIXFMT_BGRA), @(FUXI_PIXFMT_420F) ],
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };
    NSDictionary *ltmCaps = @{
        @"Supported": @YES,
        @"PostLTMThumbnailSupported": @YES,
        @"MaxOutputDimensions": @{ @"width": @512, @"height": @512, @"Width": @512, @"Height": @512 },
        @"SupportedPixelFormats": @[ @(FUXI_PIXFMT_BGRA), @(FUXI_PIXFMT_420F), @(FUXI_PIXFMT_L008) ],
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };
    NSDictionary *metadataCaps = @{
        @"HumanFullBodiesMask": maskCaps,
        @"HumanSkinsMask": maskCaps,
        @"HumanHairMask": maskCaps,
        @"SkyMask": maskCaps,
        @"FocusSegmentationMask": maskCaps,
        @"LightSourceMask": maskCaps,
        @"KeypointDescriptorData": maskCaps,
        @"WeightSegmentMap": maskCaps,
        @"LTMThumbnail": ltmCaps,
        @"PreLTMThumbnail": ltmCaps,
        @"PostColorProcessingThumbnail": ltmCaps,
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };

    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
        @"FormatDescription": (__bridge id)desc,
        @"PixelFormat": @(FUXI_PIXFMT_420F),
        @"Experimental": @NO,
        @"VideoMinFrameRate": @1.0,
        @"VideoMaxFrameRate": @((double)spec->maxFps),
        @"VideoFieldOfView": isFront ? @112.0 : @77.0,
        @"VideoMinIntegrationTime": @0.00001,
        @"VideoMaxIntegrationTime": @1.0,
        @"ISOBase": @50.0,
        @"DefaultAEMaxGain": @16.0,
        @"VideoScaleFactor": @1.0,
        @"VideoIsBinned": spec->binned ? @YES : @NO,
        @"VideoBinningFactorHorizontal": spec->binned ? @2 : @1,
        @"VideoBinningFactorVertical": spec->binned ? @2 : @1,
        @"SensorWidth": @(spec->sensorW),
        @"SensorHeight": @(spec->sensorH),
        @"SensorHDRMode": @0,
        @"QuadraBinningFactor": @0,
        @"SubBandSplitEnabled": @NO,
        @"FocusPixelDataSupported": (spec->afSystem == 2) ? @YES : @NO,
        @"AutoFocusSystem": @(spec->afSystem),
        @"SIFREnabled": spec->sifr ? @YES : @NO,
        @"OptimizedForMidFrameSynchronization": @NO,
        @"SensorSigningEnabled": @NO,
        @"SupportedOutputs": @{
            @"PrimaryScaler": outCaps,
            @"SecondaryScaler": outCaps,
            @"IntermediateTap": outCaps,
            @"StillImage": outCaps,
            @"StillImageIntermediateTap": outCaps,
            @"StillImageRaw": rawCaps,
            @"Raw": rawCaps,
            @"ProResRaw": rawCaps,
            @"HueMap": outCaps,
            @"SynthRefFusMap": outCaps,
            @"SensorInterfaceRaw": rawCaps,
            @"SashimiRaw": rawCaps,
            @"SushiRaw": rawCaps,
            @"FocusPixelData": rawCaps,
            @"Metadata": metadataCaps,
        },
    }];
    if (spec->fesW > 0 && spec->fesH > 0) {
        entry[@"FrontEndScalerOutputWidth"] = @(spec->fesW);
        entry[@"FrontEndScalerOutputHeight"] = @(spec->fesH);
    }
    if (spec->sifr && spec->sifrBin > 0) {
        entry[@"SIFRBinningFactor"] = @(spec->sifrBin);
    }
    CFRelease(desc);
    return [entry copy];
}

static NSDictionary *fuxi_stream_supported_properties(void) {
    return @{
        @"PortType": fuxi_prop_desc(@"String", @"ReadOnly"),
        @"SupportedPropertiesDictionary": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"SupportedFormatsArray": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"FormatIndex": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"MinimumFrameRate": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"MaximumFrameRate": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"MaximumAllowedFrameRate": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"ModuleInfo": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"SensorID": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"VideoOutputsEnabled": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"VideoOutputConfigurations": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"VideoOutputHandlers": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"BufferPoolsByOutput": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"StillImageCaptureNow": fuxi_prop_desc(@"Collection", @"WriteOnly"),
        @"StillImageCaptureNowAfterAutofocusTimeout": fuxi_prop_desc(@"Collection", @"WriteOnly"),
        @"StillImageBufferQueue": fuxi_prop_desc(@"BufferQueue", @"ReadWrite"),
        @"VideoRecordingInProgress": fuxi_prop_desc(@"Boolean", @"ReadWrite"),
        @"MultipleOutputSupportEnabled": fuxi_prop_desc(@"Boolean", @"ReadWrite"),
        @"FocalLength": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"LensFNumber": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"PixelSize": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"SensorDimensions": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"AEMaxGain": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"MemoryPoolID": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"WhiteBalanceGain": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"SupportedColorSpaces": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"VideoOutputsColorInfo": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"GeometricDistortionCorrectedRects": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"StyleEngineConfigurations": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"SensorRawOutputBufferPoolRequirements": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"ActiveNondisruptiveSwitchingFormatsSensorRawOutputBufferPoolRequirements": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"SensorRawOutputBufferPool": fuxi_prop_desc(@"BufferPool", @"ReadWrite"),
        @"SensorRawOutputBufferPools": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"SensorRawOutputRetainedBufferCount": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"SensorRawOutputRetainedBufferCounts": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"MaximumFrameRateForSensorRawOutputBufferPoolRequirements": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"SceneClassifierVersion": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"ColorSpace": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"Streaming_YCbCrMatrix": fuxi_prop_desc(@"String", @"ReadWrite"),
        @"ZoomFactor": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"MaxZoomFactor": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"MaxExposureDuration": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"ExposureMode": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"FocusMode": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"WhiteBalanceMode": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"FlashMode": fuxi_prop_desc(@"String", @"ReadWrite"),
        @"AEStability": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"AEConvergenceSpeed": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"ExposureBias": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"HistogramParams": fuxi_prop_desc(@"Collection", @"ReadWrite"),
        @"VideoStabilizationStrength": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"FrameMetadataEnabled": fuxi_prop_desc(@"Boolean", @"ReadWrite"),
        @"CameraChannelIndex": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"ClientPriority": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"Clock": fuxi_prop_desc(@"Clock", @"ReadOnly"),
    };
}

/* Must return a mutable dictionary: CMCapture!-[BWFigVideoCaptureStream
 * sourceNodeWillEmitVideoSampleBuffer:drivesCameraControls:deliversStills:]
 * (0x1b04e72dc -> 0x1b04e7368) mutates MetadataDictionary in-place via
 * setObject:forKeyedSubscript:. */
static NSMutableDictionary *fuxi_make_frame_metadata(const FuxiStreamStorage *st, int32_t fmtIdx, double maxFps, CMTime pts, uint64_t frameNum, CVPixelBufferRef pb) {
    const bool isFront=st->isFront;
    const FuxiStreamFormatSpec *table = isFront ? kFuxiFrontFormats : kFuxiBackFormats;
    const size_t count = isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                 : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
    size_t idx = (fmtIdx >= 0 && (size_t)fmtIdx < count) ? (size_t)fmtIdx : 0u;
    const FuxiStreamFormatSpec *spec = &table[idx];
    int64_t tsNs = (pts.timescale > 0) ? (int64_t)(((__int128)pts.value * 1000000000LL) / pts.timescale) : 0;
    // ValidBufferRect is measured in output pixels. A 1x1 rectangle magnifies a single pixel.
    size_t width = pb ? CVPixelBufferGetWidth(pb) : (size_t)(spec->fesW ?: spec->sensorW);
    size_t height = pb ? CVPixelBufferGetHeight(pb) : (size_t)(spec->fesH ?: spec->sensorH);
    NSDictionary *unitRect = @{ @"X": @0.0, @"Y": @0.0, @"Width": @1.0, @"Height": @1.0 };
    return [NSMutableDictionary dictionaryWithDictionary:@{
        @"PortType": (__bridge NSString *)st->portType,
        @"SensorID": isFront ? @0x0914 : (st->isUltra ? @0x0972 : @0x0904),
        @"RawSensorWidth": @(spec->sensorW),
        @"RawSensorHeight": @(spec->sensorH),
        @"QuadraBinningFactor": @1,
        @"FinalCropRect": [NSMutableDictionary dictionaryWithDictionary:unitRect],
        @"TotalSensorCropRect": [NSMutableDictionary dictionaryWithDictionary:unitRect],
        @"ValidBufferRect": [@{@"X":@0, @"Y":@0, @"Width":@(width), @"Height":@(height)} mutableCopy],
        @"ExposureTime": @(1.0 / 30.0),
        @"CurrentFrameRate": @(maxFps > 0.0 ? maxFps : 30.0),
        @"Gain": @1.0,
        @"NormalizedSNR": @25.0,
        @"LuxLevel": @500,
        @"FocalLenIn35mmFilm": isFront ? @23 : (st->isUltra ? @13 : @26),
        @"Timestamp": @(tsNs),
        @"FrameCount": @(frameNum),
        @"FocusPosition": @128,
        @"CurrentFocusPosition": @128,
        @"AEStable": @YES,
        @"AFStable": @YES,
        @"AWBStable": @YES,
    }];
}

static NSDictionary *fuxi_color_info_for_params(NSString *outID,
                                                uint32_t pixfmt,
                                                int32_t width,
                                                int32_t height,
                                                int32_t colorSpace) {
    /* Exact match for CMCapture!+[BWVideoFormat colorSpacePropertiesWithSourceColorSpace:...]
     * (0x1b047cb6c), sub_1b047abcc (isFullRange), sub_1b0465710 (is422_10bit),
     * sub_1b0480410 (StillImage firmware override), and
     * +[BWVideoFormat pixelBufferAttachmentsForColorSpaceProperties:] (0x1b05551a4),
     * checked via isEqualToDictionary: in BWMultiStreamCameraSourceNode.m:15572/15578/15588. */
    const bool isWideColor = (colorSpace == 1 || colorSpace == 2 || colorSpace == 5);
    const bool isStillOut = ([outID isEqualToString:@"StillImage"] ||
                             [outID isEqualToString:@"StillImageIntermediateTap"]);

    CFStringRef primaries = kCVImageBufferColorPrimaries_ITU_R_709_2;
    CFStringRef matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
    CFStringRef transfer = kCVImageBufferTransferFunction_ITU_R_709_2;

    if (pixfmt == FUXI_PIXFMT_420V) {
        int32_t maxDim = (width > height) ? width : height;
        if (maxDim >= 960) {
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
            if (isWideColor) primaries = kCVImageBufferColorPrimaries_P3_D65;
        }
    } else if (pixfmt == FUXI_PIXFMT_420F) {
        matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        if (isWideColor) primaries = kCVImageBufferColorPrimaries_P3_D65;
    } else if (pixfmt == FUXI_PIXFMT_XF20) {
        /* 'xf20' is 10-bit 4:2:0 full-range (sub_1b047abcc('xf20')==1, sub_1b0465710==0).
         * For StillImage with usesFirmwareStillImageOutput && stillImageOutputRequires10BitPixelFormat,
         * sub_1b0480410 returns case 1 (709/601/709) for sRGB and case 3 (P3/601/709) for wide color. */
        if (isStillOut) {
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
            if (isWideColor) primaries = kCVImageBufferColorPrimaries_P3_D65;
        } else if (colorSpace == 3) {
            primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        } else if (isWideColor) {
            primaries = kCVImageBufferColorPrimaries_P3_D65;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        } else {
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        }
    } else if (pixfmt == FUXI_PIXFMT_X420) {
        /* 'x420' is 10-bit 4:2:0 video-range (sub_1b047abcc('x420')==0, sub_1b0465710==0).
         * sub_1b0480410 maps StillImage wide-color to case 7 (P3/601/HLG) and sRGB to case 1. */
        if (isStillOut) {
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
            if (isWideColor) {
                primaries = kCVImageBufferColorPrimaries_P3_D65;
                transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
            }
        } else if (colorSpace == 3) {
            primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        } else if (isWideColor) {
            primaries = kCVImageBufferColorPrimaries_P3_D65;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        }
    } else if (pixfmt == FUXI_PIXFMT_X422) {
        /* 'x422' is 10-bit 4:2:2 video-range (sub_1b0465710('x422')==1 -> case 2 for sRGB). */
        if (colorSpace == 3) {
            primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        } else if (isWideColor) {
            primaries = kCVImageBufferColorPrimaries_P3_D65;
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
            transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        } else {
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        }
    }

    return @{
        (__bridge NSString *)kCVImageBufferColorPrimariesKey: (__bridge NSString *)primaries,
        (__bridge NSString *)kCVImageBufferYCbCrMatrixKey: (__bridge NSString *)matrix,
        (__bridge NSString *)kCVImageBufferTransferFunctionKey: (__bridge NSString *)transfer,
    };
}

static NSDictionary *fuxi_color_info_for_output(const FuxiStreamStorage *st, NSString *outID) {
    uint32_t pixfmt = FUXI_PIXFMT_420F;
    int32_t width = 1280;
    int32_t height = 720;
    int32_t colorSpace = 0;

    if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, CFSTR("ColorSpace"))) {
        CFTypeRef csVal = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, CFSTR("ColorSpace"));
        if (csVal && [(__bridge id)csVal respondsToSelector:@selector(intValue)]) {
            colorSpace = [(__bridge id)csVal intValue];
        }
    }
    if (st->outputConfigs) {
        NSDictionary *allCfgs = (__bridge NSDictionary *)st->outputConfigs;
        id rawCfg = [allCfgs isKindOfClass:NSDictionary.class] ? allCfgs[outID] : nil;
        if ([rawCfg isKindOfClass:NSDictionary.class]) {
            NSDictionary *cfg = (NSDictionary *)rawCfg;
            id fObj = cfg[@"PixelFormat"] ?: cfg[@"OutputPixelFormat"];
            id wObj = cfg[@"Width"] ?: cfg[@"OutputWidth"];
            id hObj = cfg[@"Height"] ?: cfg[@"OutputHeight"];
            id csObj = cfg[@"ColorSpace"];
            if ([fObj respondsToSelector:@selector(unsignedIntValue)]) pixfmt = [fObj unsignedIntValue];
            if ([wObj respondsToSelector:@selector(intValue)]) width = [wObj intValue];
            if ([hObj respondsToSelector:@selector(intValue)]) height = [hObj intValue];
            if ([csObj respondsToSelector:@selector(intValue)]) colorSpace = [csObj intValue];
        }
    }

    return fuxi_color_info_for_params(outID, pixfmt, width, height, colorSpace);
}

/* Exact 6 CoreVideo keys required by CMCapture!-[BWFigVideoCaptureDevice sensorRawPixelFormat]
 * (0x1b0481268 -> sub_1b0481330, verified via zword GOT resolution) and FigCaptureSession.m:10539.
 * PixelFormatType = 'bxc8' (kCVPixelFormatType_VersatileSenselArray10CompandedIn8), verified in
 * CoreVideo (dyld_shared_cache_arm64e.09) and CMCapture!BWPhotoEncoderController. */
static NSDictionary *fuxi_sensor_raw_pool_requirements(const FuxiStreamStorage *st) {
    const FuxiStreamFormatSpec *table = st->isFront ? kFuxiFrontFormats : kFuxiBackFormats;
    const size_t count = st->isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                     : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
    size_t idx = (st->formatIndex >= 0 && (size_t)st->formatIndex < count) ? (size_t)st->formatIndex : 0u;
    const FuxiStreamFormatSpec *spec = &table[idx];
    return @{
        @"MinimumBufferCount": @4,
        @"Width": @(spec->sensorW),
        @"Height": @(spec->sensorH),
        @"BytesPerRowAlignment": @64,
        @"PlaneAlignment": @4096,
        @"PixelFormatType": @(FUXI_PIXFMT_BXC8),
    };
}

static CVPixelBufferRef fuxi_create_filled_pixel_buffer(FuxiStreamStorage *st,
                                                        NSString *outputID,
                                                        NSDictionary *cfg,
                                                        CVPixelBufferPoolRef pool,
                                                        bool stillOnly) {
    uint32_t width = 1280u;
    uint32_t height = 720u;
    uint32_t pixfmt = FUXI_PIXFMT_420F;
    if ([cfg isKindOfClass:NSDictionary.class]) {
        id wObj = cfg[@"Width"] ?: cfg[@"OutputWidth"];
        id hObj = cfg[@"Height"] ?: cfg[@"OutputHeight"];
        id fObj = cfg[@"PixelFormat"] ?: cfg[@"OutputPixelFormat"];
        if ([wObj isKindOfClass:NSNumber.class]) {
            uint32_t w = [wObj unsignedIntValue];
            if (w >= 64 && w <= 4896) width = w;
        }
        if ([hObj isKindOfClass:NSNumber.class]) {
            uint32_t h = [hObj unsignedIntValue];
            if (h >= 64 && h <= 4896) height = h;
        }
        if ([fObj isKindOfClass:NSNumber.class]) {
            uint32_t f = [fObj unsignedIntValue];
            if (f != 0) pixfmt = f;
        }
    }

    CVPixelBufferRef pb = NULL;
    CVReturn cr = kCVReturnError;
    if (pool) {
        if (stillOnly) {
            cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        } else {
            /* Strict bounded backpressure for continuous preview: cap in-flight pool
             * allocations so slow software BWPixelTransferNode scaling can never grow
             * cameracaptured into a Jetsam OOM storm, and NEVER fall back to unpooled
             * CVPixelBufferCreate() for preview frames. */
            NSUInteger maxBufs = 4u;
            CFDictionaryRef poolAttrs = CVPixelBufferPoolGetAttributes(pool);
            if (poolAttrs) {
                id minObj = ((__bridge NSDictionary *)poolAttrs)[(__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey];
                if ([minObj respondsToSelector:@selector(unsignedIntegerValue)]) {
                    NSUInteger minCount = [minObj unsignedIntegerValue];
                    if (minCount > maxBufs) maxBufs = minCount;
                }
            }
            if (maxBufs > 6u) maxBufs = 6u;
            NSDictionary *aux = @{
                (__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(maxBufs),
            };
            cr = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault, pool, (__bridge CFDictionaryRef)aux, &pb);
            if (cr != kCVReturnSuccess || !pb) {
                uint64_t drops = __atomic_add_fetch(&st->poolDrops, 1ULL, __ATOMIC_RELAXED);
                if (drops == 1ULL || (drops % 300ULL) == 0ULL) {
                    fuxi_cam_log("stream(%s) preview pool backpressure drop #%llu out=%s cr=%d maxBufs=%lu",
                                 st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"),
                                 (unsigned long long)drops,
                                 outputID ? outputID.UTF8String : "?",
                                 (int)cr, (unsigned long)maxBufs);
                }
                return NULL;
            }
        }
    } else if (!stillOnly) {
        uint64_t drops = __atomic_add_fetch(&st->noPoolDrops, 1ULL, __ATOMIC_RELAXED);
        if (drops == 1ULL || (drops % 300ULL) == 0ULL) {
            fuxi_cam_log("stream(%s) preview waiting for graph BufferPool (skip #%llu out=%s)",
                         st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"),
                         (unsigned long long)drops,
                         outputID ? outputID.UTF8String : "?");
        }
        return NULL;
    }

    if ((cr != kCVReturnSuccess || !pb) && stillOnly) {
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        cr = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixfmt,
                                 (__bridge CFDictionaryRef)attrs, &pb);
        if (cr != kCVReturnSuccess || !pb) {
            pixfmt = FUXI_PIXFMT_420F;
            cr = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixfmt,
                                     (__bridge CFDictionaryRef)attrs, &pb);
        }
    }
    if (cr != kCVReturnSuccess || !pb) return NULL;

    const OSType actualFmt = CVPixelBufferGetPixelFormatType(pb);
    const uint32_t actualW = (uint32_t)CVPixelBufferGetWidth(pb);
    const uint32_t actualH = (uint32_t)CVPixelBufferGetHeight(pb);

    os_unfair_lock_lock(&gLiveLock);
    os_unfair_lock_lock(&st->lock);
    bool active = !st->invalidated && (stillOnly || st->running);
    bool tele = st->teleActive;
    double rate = st->maxFps < st->maxAllowedFps ? st->maxFps : st->maxAllowedFps;
    os_unfair_lock_unlock(&st->lock);
    const uint32_t sensor = st->isFront ? 1u : (st->isUltra ? 2u : (tele ? 3u : 0u));
    const uint32_t mode = (!st->isFront && rate > 30.0) ? 1u : (sensor == 2 ? 2u : 0u);
    if (active) fuxi_live_ensure_started(sensor, mode);
    if (!active || !gLiveRawBuf || gLiveSensor != sensor || gLiveMode != mode) {
        os_unfair_lock_unlock(&gLiveLock);
        CFRelease(pb);
        return NULL;
    }
    gLiveOwner = st;
    __atomic_fetch_add(&gCamFills, 1, __ATOMIC_RELAXED);
    bool filled = false;
    if (CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess) {
        if (CVPixelBufferGetPlaneCount(pb) == 2 && !((actualW | actualH)&1u)) {
            uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb,0);
            uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb,1);
            size_t ys=CVPixelBufferGetBytesPerRowOfPlane(pb,0), uvs=CVPixelBufferGetBytesPerRowOfPlane(pb,1);
            bool ten = fuxi_camera_is_10bit_biplanar(actualFmt);
            size_t row = (size_t)actualW * (ten ? 2 : 1);
            if (y && uv && ys >= row && uvs >= row &&
                (ten || actualFmt == FUXI_PIXFMT_420F || actualFmt == FUXI_PIXFMT_420V)) {
                if (ten) fuxi_live_fill_nv12_10bit(y,ys,uv,uvs,actualW,actualH);
                else fuxi_live_fill_nv12(y,ys,uv,uvs,actualW,actualH);
                filled = true;
            }
        } else if (actualFmt == FUXI_PIXFMT_BGRA) {
            uint8_t *base = CVPixelBufferGetBaseAddress(pb);
            size_t pitch = CVPixelBufferGetBytesPerRow(pb);
            if (base && pitch >= (size_t)actualW*4) {
                fuxi_live_fill_bgra(base,pitch,actualW,actualH);
                filled = true;
            }
        }
        CVPixelBufferUnlockBaseAddress(pb,0);
    }
    os_unfair_lock_unlock(&gLiveLock);
    if (!filled) { CFRelease(pb); return NULL; }

    int32_t cs = 0;
    if ([cfg isKindOfClass:NSDictionary.class] && [cfg[@"ColorSpace"] respondsToSelector:@selector(intValue)]) {
        cs = [cfg[@"ColorSpace"] intValue];
    }
    NSDictionary *colorInfo = fuxi_color_info_for_params(outputID ?: @"PrimaryScaler", actualFmt,
                                                         (int32_t)actualW, (int32_t)actualH, cs);
    CVBufferSetAttachments(pb, (__bridge CFDictionaryRef)colorInfo, kCVAttachmentMode_ShouldPropagate);
    return pb;
}

static void fuxi_deliver_frame(FuxiStreamStorage *st, bool stillOnly, NSDictionary *stillOpts) {
    @autoreleasepool {
    NSDictionary *enabled = nil;
    NSDictionary *configs = nil;
    NSDictionary *handlers = nil;
    NSDictionary *pools = nil;
    CMBufferQueueRef stillQ = NULL;
    int32_t fmtIdx = 0;
    double maxFps = 30.0;
    os_unfair_lock_lock(&st->lock);
    if (st->invalidated || (!stillOnly && !st->running)) {
        os_unfair_lock_unlock(&st->lock);
        return;
    }
    fmtIdx = st->formatIndex;
    maxFps = MIN(st->maxFps, st->maxAllowedFps);
    if (st->isFront && maxFps > 30) maxFps = 30;
    enabled = st->outputsEnabled ? [(__bridge NSDictionary *)st->outputsEnabled copy] : nil;
    configs = st->outputConfigs ? [(__bridge NSDictionary *)st->outputConfigs copy] : nil;
    handlers = st->outputHandlers ? [(__bridge NSDictionary *)st->outputHandlers copy] : nil;
    pools = st->bufferPools ? [(__bridge NSDictionary *)st->bufferPools copy] : nil;
    if (stillOnly && st->stillBufferQueue) {
        stillQ = (CMBufferQueueRef)CFRetain(st->stillBufferQueue);
    }
    os_unfair_lock_unlock(&st->lock);

    CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
    bool delivered = false;
    if (handlers && handlers.count > 0) {
        for (NSString *outID in handlers) {
            if (stillOnly) {
                if (![outID isEqualToString:@"StillImage"]) continue;
            } else {
                if (![outID isEqualToString:@"PrimaryScaler"] &&
                    ![outID isEqualToString:@"SecondaryScaler"] &&
                    ![outID isEqualToString:@"IntermediateTap"]) {
                    continue;
                }
            }
            if (!stillOnly && enabled && enabled.count > 0) {
                id enObj = enabled[outID];
                if (!enObj || ([enObj respondsToSelector:@selector(boolValue)] && ![enObj boolValue])) continue;
            }

            NSDictionary *outHandlers = handlers[outID];
            if (![outHandlers isKindOfClass:NSDictionary.class]) continue;
            id pbBlockObj = outHandlers[@"PixelBufferHandler"];
            id sbBlockObj = outHandlers[@"SampleBufferHandler"] ?: outHandlers[@"DataBufferHandler"];
            if (!pbBlockObj && !sbBlockObj) continue;

            NSDictionary *cfg = [configs isKindOfClass:NSDictionary.class] ? configs[outID] : nil;
            CVPixelBufferPoolRef pool = NULL;
            if ([pools isKindOfClass:NSDictionary.class]) {
                id pObj = pools[outID];
                if (pObj && CFGetTypeID((__bridge CFTypeRef)pObj) == CVPixelBufferPoolGetTypeID()) {
                    pool = (__bridge CVPixelBufferPoolRef)pObj;
                }
            }
            if (!pool && [cfg isKindOfClass:NSDictionary.class]) {
                id pObj = cfg[@"BufferPool"];
                if (pObj && CFGetTypeID((__bridge CFTypeRef)pObj) == CVPixelBufferPoolGetTypeID()) {
                    pool = (__bridge CVPixelBufferPoolRef)pObj;
                }
            }

            uint64_t t0=mach_absolute_time();
            CVPixelBufferRef pb = fuxi_create_filled_pixel_buffer(st, outID, cfg, pool, stillOnly);
            uint64_t t1=mach_absolute_time();
            if (!stillOnly && [outID isEqualToString:@"PrimaryScaler"]) {
                uint64_t n=__atomic_add_fetch(&st->attempts506,1,__ATOMIC_RELAXED);
                if(pb) __atomic_add_fetch(&st->ok506,1,__ATOMIC_RELAXED);
                if(n%15==1){
                    mach_timebase_info_data_t tb;
                    mach_timebase_info(&tb);
                    fuxi_cam_log("COUNT506 t=%.3f rec=%d attempts=%llu ok=%llu drops=%llu",t0*(double)tb.numer/tb.denom/1e9,(int)st->recordingInProgress,n,st->ok506,st->poolDrops);
                }
            }
            if (!pb) continue;

            if (!stillOnly) {
                os_unfair_lock_lock(&st->lock);
                bool activeNow = !st->invalidated && st->running;
                os_unfair_lock_unlock(&st->lock);
                if (!activeNow) {
                    CFRelease(pb);
                    break;
                }
            }

            uint64_t seq = __atomic_load_n(&st->framesSent, __ATOMIC_RELAXED) + 1ULL;
            NSMutableDictionary *meta = fuxi_make_frame_metadata(st, fmtIdx, maxFps, pts, seq, pb);
            if (stillOnly && [stillOpts isKindOfClass:NSDictionary.class]) {
                for (NSString *sk in @[ @"SettingsID", @"CaptureSettingsID", @"StillImageCaptureType", @"CaptureType" ]) {
                    if (stillOpts[sk]) meta[sk] = stillOpts[sk];
                }
            }
            CVBufferSetAttachment(pb, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                                  kCVAttachmentMode_ShouldPropagate);

            bool sentThisOut = false;
            if (pbBlockObj) {
                FuxiPixelBufferHandler h = (FuxiPixelBufferHandler)pbBlockObj;
                h(pb, pts);
                sentThisOut = true;
            } else if (sbBlockObj) {
                CMVideoFormatDescriptionRef fdesc = NULL;
                if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fdesc) == noErr && fdesc) {
                    CMSampleTimingInfo timing = {
                        .duration = CMTimeMakeWithSeconds(1.0 / maxFps, 60000),
                        .presentationTimeStamp = pts,
                        .decodeTimeStamp = kCMTimeInvalid,
                    };
                    CMSampleBufferRef sbuf = NULL;
                    if (CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pb, true, NULL, NULL, fdesc, &timing, &sbuf) == noErr && sbuf) {
                        CMSetAttachment(sbuf, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                                        kCMAttachmentMode_ShouldPropagate);
                        FuxiSampleBufferHandler h = (FuxiSampleBufferHandler)sbBlockObj;
                        h(sbuf);
                        CFRelease(sbuf);
                        sentThisOut = true;
                    }
                    CFRelease(fdesc);
                }
            }
            if(!stillOnly && seq%15==0){
                mach_timebase_info_data_t tb;
                mach_timebase_info(&tb);
                double us=tb.numer/(1000.0*tb.denom);
                fuxi_cam_log("TIME503 seq=%llu at=%.3f fill_us=%.1f send_us=%.1f", (unsigned long long)seq,t0*us/1000000.,(t1-t0)*us,(mach_absolute_time()-t1)*us);
            }
            OSType pbFmt = CVPixelBufferGetPixelFormatType(pb);
            unsigned pbW = (unsigned)CVPixelBufferGetWidth(pb);
            unsigned pbH = (unsigned)CVPixelBufferGetHeight(pb);
            int pbPlanar = CVPixelBufferIsPlanar(pb) ? 1 : 0;
            unsigned long pbPlanes = (unsigned long)CVPixelBufferGetPlaneCount(pb);
            CFRelease(pb);

            if (sentThisOut) {
                delivered = true;
                uint64_t n = __atomic_add_fetch(&st->framesSent, 1ULL, __ATOMIC_RELAXED);
                uint64_t sn = stillOnly ? 0ULL : __atomic_add_fetch(&st->startFramesSent, 1ULL, __ATOMIC_RELAXED);
                if (stillOnly || sn == 1ULL || sn == 15ULL || (sn % 300ULL) == 0ULL) {
                    uint8_t b0 = (uint8_t)((pbFmt >> 24) & 0xffu);
                    uint8_t b1 = (uint8_t)((pbFmt >> 16) & 0xffu);
                    uint8_t b2 = (uint8_t)((pbFmt >> 8) & 0xffu);
                    uint8_t b3 = (uint8_t)(pbFmt & 0xffu);
                    fuxi_cam_log("stream(%s) delivered frame #%llu (sess=%llu) out=%s still=%d fmt=%c%c%c%c(0x%08x) %ux%u planar=%d/%lu pool=%d",
                                 st->isFront ? "Front-IMG" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"),
                                 (unsigned long long)n, (unsigned long long)sn,
                                 outID.UTF8String ?: "?", stillOnly ? 1 : 0,
                                 (b0 >= 32 && b0 < 127) ? (char)b0 : '?',
                                 (b1 >= 32 && b1 < 127) ? (char)b1 : '?',
                                 (b2 >= 32 && b2 < 127) ? (char)b2 : '?',
                                 (b3 >= 32 && b3 < 127) ? (char)b3 : '?',
                                 (unsigned)pbFmt,
                                 pbW, pbH, pbPlanar, pbPlanes, pool != NULL ? 1 : 0);
                }
                if (stillOnly && pool) {
                    CVPixelBufferPoolFlush(pool, kCVPixelBufferPoolFlushExcessBuffers);
                }
            }
        }
    }

    if (stillOnly && stillQ) {
        if (!delivered) {
            CVPixelBufferRef pb = fuxi_create_filled_pixel_buffer(st, @"StillImage", nil, NULL, true);
            if (pb) {
                uint64_t seq = __atomic_load_n(&st->framesSent, __ATOMIC_RELAXED) + 1ULL;
                NSMutableDictionary *meta = fuxi_make_frame_metadata(st, fmtIdx, maxFps, pts, seq, pb);
                if ([stillOpts isKindOfClass:NSDictionary.class]) {
                    for (NSString *sk in @[ @"SettingsID", @"CaptureSettingsID", @"StillImageCaptureType", @"CaptureType" ]) {
                        if (stillOpts[sk]) meta[sk] = stillOpts[sk];
                    }
                }
                CVBufferSetAttachment(pb, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                                      kCVAttachmentMode_ShouldPropagate);
                CMVideoFormatDescriptionRef fdesc = NULL;
                if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fdesc) == noErr && fdesc) {
                    CMSampleTimingInfo timing = {
                        .duration = CMTimeMakeWithSeconds(1.0 / maxFps, 60000),
                        .presentationTimeStamp = pts,
                        .decodeTimeStamp = kCMTimeInvalid,
                    };
                    CMSampleBufferRef sbuf = NULL;
                    if (CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pb, true, NULL, NULL, fdesc, &timing, &sbuf) == noErr && sbuf) {
                        CMSetAttachment(sbuf, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                                        kCMAttachmentMode_ShouldPropagate);
                        (void)CMBufferQueueEnqueue(stillQ, sbuf);
                        CFRelease(sbuf);
                        fuxi_cam_log("stream(%s) enqueued still frame into StillImageBufferQueue",
                                     st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"));
                    }
                    CFRelease(fdesc);
                }
                CFRelease(pb);
            }
        }
        CFRelease(stillQ);
    }
    } /* @autoreleasepool */
}

static void fuxi_stream_stop_timer_locked(FuxiStreamStorage *st) {
    if (st->timer) {
        dispatch_source_t t = (dispatch_source_t)CFBridgingRelease(st->timer);
        st->timer = NULL;
        dispatch_source_cancel(t);
    }
    st->running = false;
}

static void fuxi_release_live(FuxiStreamStorage *st) {
    os_unfair_lock_lock(&gLiveLock);
    os_unfair_lock_lock(&st->lock);
    bool stopped = !st->running;
    os_unfair_lock_unlock(&st->lock);
    if (stopped && gLiveOwner == st) {
        gLiveCall(gLiveConn,1,NULL,0,NULL,NULL);
        gLiveOwner=NULL;
        gLiveSensor=gLiveMode=UINT32_MAX;
    }
    os_unfair_lock_unlock(&gLiveLock);
}

static void fuxi_stream_invalidate(FuxiBaseObjectRef obj) {
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return;
    os_unfair_lock_lock(&st->lock);
    st->invalidated = true;
    fuxi_stream_stop_timer_locked(st);
    os_unfair_lock_unlock(&st->lock);
    fuxi_release_live(st);
}

static void fuxi_stream_finalize(FuxiBaseObjectRef obj) {
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return;
    fuxi_stream_invalidate(obj);
    if (st->portType) { CFRelease(st->portType); st->portType = NULL; }
    if (st->supportedProps) { CFRelease(st->supportedProps); st->supportedProps = NULL; }
    if (st->supportedFormats) { CFRelease(st->supportedFormats); st->supportedFormats = NULL; }
    if (st->moduleInfo) { CFRelease(st->moduleInfo); st->moduleInfo = NULL; }
    if (st->outputsEnabled) { CFRelease(st->outputsEnabled); st->outputsEnabled = NULL; }
    if (st->outputConfigs) { CFRelease(st->outputConfigs); st->outputConfigs = NULL; }
    if (st->outputHandlers) { CFRelease(st->outputHandlers); st->outputHandlers = NULL; }
    if (st->bufferPools) { CFRelease(st->bufferPools); st->bufferPools = NULL; }
    if (st->stillBufferQueue) { CFRelease(st->stillBufferQueue); st->stillBufferQueue = NULL; }
    if (st->extraProps) { CFRelease(st->extraProps); st->extraProps = NULL; }
    if (st->queue) {
        dispatch_queue_t q = (dispatch_queue_t)CFBridgingRelease(st->queue);
        st->queue = NULL;
        dispatch_sync(q, ^{});
    }
}

static CFStringRef fuxi_stream_copy_debug(FuxiBaseObjectRef obj) {
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("<FuxiCaptureStream %p %s>"),
                                    obj, (st && st->isFront) ? "Front-OV32C" : "Back-IMX800");
}

static NSDictionary *fuxi_default_output_configs(void);

static OSStatus fuxi_stream_copy_property(FuxiBaseObjectRef obj, CFStringRef key, CFAllocatorRef alloc, void *valueOut) {
    (void)alloc;
    if (!obj || !key || !valueOut) return kFuxiErrParam;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;
    os_unfair_lock_lock(&st->lock);
    if (st->invalidated) {
        os_unfair_lock_unlock(&st->lock);
        return kFuxiErrInvalidated;
    }

    CFTypeRef val = NULL;
    OSStatus err = noErr;
    NSString *k = (__bridge NSString *)key;
    if ([k isEqualToString:@"PortType"]) {
        val = st->portType ? CFRetain(st->portType) : NULL;
    } else if ([k isEqualToString:@"SupportedPropertiesDictionary"]) {
        val = st->supportedProps ? CFRetain(st->supportedProps) : NULL;
    } else if ([k isEqualToString:@"SupportedFormatsArray"]) {
        val = st->supportedFormats ? CFRetain(st->supportedFormats) : NULL;
    } else if ([k isEqualToString:@"FormatIndex"]) {
        val = CFBridgingRetain(@(st->formatIndex));
    } else if ([k isEqualToString:@"MinimumFrameRate"]) {
        val = CFBridgingRetain(@(st->minFps));
    } else if ([k isEqualToString:@"MaximumFrameRate"]) {
        val = CFBridgingRetain(@(st->maxFps));
    } else if ([k isEqualToString:@"MaximumAllowedFrameRate"]) {
        val = CFBridgingRetain(@(st->maxAllowedFps));
    } else if ([k isEqualToString:@"ModuleInfo"]) {
        val = st->moduleInfo ? CFRetain(st->moduleInfo) : NULL;
    } else if ([k isEqualToString:@"SensorID"]) {
        val = CFBridgingRetain(st->isFront ? @0x0914 : (st->isUltra ? @0x0972 : @0x0904));
    } else if ([k isEqualToString:@"FocalLength"]) {
        val = CFBridgingRetain(st->isFront ? @(2.22f) : (st->isUltra ? @(1.7f) : @(4.25f)));
    } else if ([k isEqualToString:@"LensFNumber"]) {
        val = CFBridgingRetain(st->isFront ? @(1.9f) : @(1.6f));
    } else if ([k isEqualToString:@"PixelSize"]) {
        /* Required by BWFigVideoCaptureStream init (0.0 < pixelSize < 100.0 microns). */
        val = CFBridgingRetain(st->isFront ? @(1.0f) : @(1.22f));
    } else if ([k isEqualToString:@"SensorDimensions"]) {
        val = CFBridgingRetain(st->isFront
                                   ? @{ @"width": @4896, @"height": @4896 }
                                   : @{ @"width": @4224, @"height": @3024 });
    } else if ([k isEqualToString:@"AEMaxGain"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@(16.0f));
        } else {
            val = CFBridgingRetain(@(16.0f));
        }
    } else if ([k isEqualToString:@"MemoryPoolID"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@0);
        } else {
            val = CFBridgingRetain(@0);
        }
    } else if ([k isEqualToString:@"WhiteBalanceGain"]) {
        val = CFBridgingRetain(@{ @"Red": @1.0f, @"Green": @1.0f, @"Blue": @1.0f });
    } else if ([k isEqualToString:@"SupportedColorSpaces"]) {
        val = CFBridgingRetain(@[ @0 ]);
    } else if ([k isEqualToString:@"VideoOutputsColorInfo"]) {
        NSArray<NSString *> *outs = @[
            @"PrimaryScaler",
            @"SecondaryScaler",
            @"IntermediateTap",
            @"StillImage",
            @"StillImageIntermediateTap",
            @"StillImageRaw",
            @"Raw",
            @"ProResRaw",
            @"HueMap",
        ];
        NSMutableDictionary *colorMap = [NSMutableDictionary dictionaryWithCapacity:outs.count];
        for (NSString *outID in outs) {
            colorMap[outID] = fuxi_color_info_for_output(st, outID);
        }
        val = CFBridgingRetain([colorMap copy]);
    } else if ([k isEqualToString:@"GeometricDistortionCorrectedRects"]) {
        /* Verified from CMCapture!csu_createResolvedStreamFormatsDict (0x1b07b5780..0x1b07b57a4,
         * 0x1b07b70e0 -> 0x1b07b5980): FigCaptureSourceBackingsProvider requires rects[@"PrimaryScaler"]
         * (non-nil CGRect dictionary representation parsed via FigCFDictionaryGetCGRectIfPresent at
         * 0x1b05aee5c / 0x1b0967ab0, where height / nativeHeight <= 1.0). Returning @{} caused
         * Fig assert "gdcRectForPrimaryScaler" -> [resolvedStreamFormats removeAllObjects], leaving
         * FrontSuperWide with 0 formats and crashing Camera.app in AVCaptureMultiCamSession. */
        const FuxiStreamFormatSpec *table = st->isFront ? kFuxiFrontFormats : kFuxiBackFormats;
        const size_t count = st->isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                         : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
        size_t idx = (st->formatIndex >= 0 && (size_t)st->formatIndex < count) ? (size_t)st->formatIndex : 0u;
        int32_t outW = (table[idx].fesW > 0) ? table[idx].fesW : table[idx].sensorW;
        int32_t outH = (table[idx].fesH > 0) ? table[idx].fesH : table[idx].sensorH;
        if (st->outputConfigs && [(__bridge id)st->outputConfigs isKindOfClass:NSDictionary.class]) {
            id psRaw = ((__bridge NSDictionary *)st->outputConfigs)[@"PrimaryScaler"];
            if ([psRaw isKindOfClass:NSDictionary.class]) {
                NSDictionary *ps = (NSDictionary *)psRaw;
                int32_t cfgW = [ps[@"Width"] respondsToSelector:@selector(intValue)] ? [ps[@"Width"] intValue] : 0;
                int32_t cfgH = [ps[@"Height"] respondsToSelector:@selector(intValue)] ? [ps[@"Height"] intValue] : 0;
                if (cfgW > 0 && cfgH > 0) {
                    outW = cfgW;
                    outH = cfgH;
                }
            }
        }
        NSDictionary *rect = @{
            @"X": @0.0,
            @"Y": @0.0,
            @"Width": @((double)outW),
            @"Height": @((double)outH),
        };
        val = CFBridgingRetain(@{
            @"PrimaryScaler": rect,
            @"SecondaryScaler": rect,
            @"StillImage": rect,
            @"IntermediateTap": rect,
        });
    } else if ([k isEqualToString:@"StyleEngineConfigurations"] ||
               [k isEqualToString:@"HistogramParams"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@{});
        } else {
            val = CFBridgingRetain(@{});
        }
    } else if ([k isEqualToString:@"SensorRawOutputBufferPoolRequirements"]) {
        val = CFBridgingRetain(fuxi_sensor_raw_pool_requirements(st));
    } else if ([k isEqualToString:@"ActiveNondisruptiveSwitchingFormatsSensorRawOutputBufferPoolRequirements"]) {
        val = CFBridgingRetain(@[ fuxi_sensor_raw_pool_requirements(st) ]);
    } else if ([k isEqualToString:@"SensorRawOutputBufferPool"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : NULL;
        }
    } else if ([k isEqualToString:@"SensorRawOutputBufferPools"] ||
               [k isEqualToString:@"SensorRawOutputRetainedBufferCounts"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@{});
        } else {
            val = CFBridgingRetain(@{});
        }
    } else if ([k isEqualToString:@"SensorRawOutputRetainedBufferCount"] ||
               [k isEqualToString:@"SceneClassifierVersion"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@0);
        } else {
            val = CFBridgingRetain(@0);
        }
    } else if ([k isEqualToString:@"MaximumFrameRateForSensorRawOutputBufferPoolRequirements"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@(st->maxFps));
        } else {
            val = CFBridgingRetain(@(st->maxFps));
        }
    } else if ([k isEqualToString:@"MaxZoomFactor"]) {
        val = CFBridgingRetain(@16.0);
    } else if ([k isEqualToString:@"CameraChannelIndex"]) {
        val = CFBridgingRetain(st->isFront ? @1 : (st->isUltra ? @2 : @0));
    } else if ([k isEqualToString:@"MaxExposureDuration"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@(1.0 / 30.0));
        } else {
            val = CFBridgingRetain(@(1.0 / 30.0));
        }
    } else if ([k isEqualToString:@"Streaming_YCbCrMatrix"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFRetain(kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        } else {
            val = CFRetain(kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        }
    } else if ([k isEqualToString:@"ZoomFactor"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@1.0);
        } else {
            val = CFBridgingRetain(@1.0);
        }
    } else if ([k isEqualToString:@"ColorSpace"] ||
               [k isEqualToString:@"VideoStabilizationStrength"] ||
               [k isEqualToString:@"AEStability"] ||
               [k isEqualToString:@"AEConvergenceSpeed"] ||
               [k isEqualToString:@"ExposureBias"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@0);
        } else {
            val = CFBridgingRetain(@0);
        }
    } else if ([k isEqualToString:@"ExposureMode"] ||
               [k isEqualToString:@"FocusMode"] ||
               [k isEqualToString:@"WhiteBalanceMode"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@2);
        } else {
            val = CFBridgingRetain(@2);
        }
    } else if ([k isEqualToString:@"FlashMode"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@"ForceFlashOff");
        } else {
            val = CFBridgingRetain(@"ForceFlashOff");
        }
    } else if ([k isEqualToString:@"FrameMetadataEnabled"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFRetain(kCFBooleanTrue);
        } else {
            val = CFRetain(kCFBooleanTrue);
        }
    } else if ([k isEqualToString:@"ClientPriority"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@0);
        } else {
            val = CFBridgingRetain(@0);
        }
    } else if ([k isEqualToString:@"VideoOutputsEnabled"]) {
        val = st->outputsEnabled ? CFRetain(st->outputsEnabled) : CFBridgingRetain(@{});
    } else if ([k isEqualToString:@"VideoOutputConfigurations"]) {
        val = st->outputConfigs ? CFRetain(st->outputConfigs) : CFBridgingRetain(fuxi_default_output_configs());
    } else if ([k isEqualToString:@"VideoOutputHandlers"]) {
        val = st->outputHandlers ? CFRetain(st->outputHandlers) : CFBridgingRetain(@{});
    } else if ([k isEqualToString:@"BufferPoolsByOutput"]) {
        val = st->bufferPools ? CFRetain(st->bufferPools) : CFBridgingRetain(@{});
    } else if ([k isEqualToString:@"StillImageBufferQueue"]) {
        val = st->stillBufferQueue ? CFRetain(st->stillBufferQueue) : NULL;
    } else if ([k isEqualToString:@"VideoRecordingInProgress"]) {
        val = CFRetain(st->recordingInProgress ? kCFBooleanTrue : kCFBooleanFalse);
    } else if ([k isEqualToString:@"MultipleOutputSupportEnabled"]) {
        val = CFRetain(st->multiOutputEnabled ? kCFBooleanTrue : kCFBooleanFalse);
    } else if ([k isEqualToString:@"Clock"]) {
        val = CFRetain(CMClockGetHostTimeClock());
    } else if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
        CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
        val = found ? CFRetain(found) : NULL;
    } else {
        err = kFuxiErrNotSupported;
    }
    os_unfair_lock_unlock(&st->lock);

    static unsigned backQueries;
    if (!st->isFront && __atomic_fetch_add(&backQueries,1,__ATOMIC_RELAXED)<80)
        fuxi_cam_log("back-query ultra=%d %s status=%d", st->isUltra,k.UTF8String,(int)err);
    if (err == noErr) {
        *(CFTypeRef *)valueOut = val;
    } else {
        fuxi_log_unknown_prop(st->isFront ? "StreamFront" : "StreamBack", "copyProp", key);
    }
    return err;
}

static void fuxi_cf_replace(CFTypeRef *slot, CFTypeRef value) {
    if (*slot) CFRelease(*slot);
    *slot = value ? CFRetain(value) : NULL;
}

static NSDictionary *fuxi_default_meta_cfg(uint32_t pixfmt, bool isLtm, bool isDataBuf) {
    const uint32_t bpp = (pixfmt == FUXI_PIXFMT_BGRA) ? 4u : 1u;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
        @"Width": @256,
        @"Height": @256,
        @"PixelFormat": @(pixfmt),
        @"BytesPerRow": @(256u * bpp),
        @"BufferPoolCountForCaptureStream": @4,
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    }];
    if (isLtm) {
        d[@"PreLTMThumbnailEnabled"] = @NO;
        d[@"PostLTMThumbnailEnabled"] = @YES;
    }
    if (isDataBuf) {
        d[@"DataBufferSize"] = @65536;
    }
    return [d copy];
}

static NSDictionary *fuxi_default_output_configs(void) {
    NSDictionary *alignOnly = @{
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };
    NSDictionary *maskCfg = fuxi_default_meta_cfg(FUXI_PIXFMT_L008, false, false);
    NSDictionary *kpCfg = fuxi_default_meta_cfg(FUXI_PIXFMT_L008, false, true);
    NSDictionary *thumbCfg = fuxi_default_meta_cfg(FUXI_PIXFMT_BGRA, false, false);
    NSDictionary *ltmCfg = fuxi_default_meta_cfg(FUXI_PIXFMT_BGRA, true, false);
    /* Pre-populated hardware output configurations matching Apple H16ISP.mediacapture:
     * BWMultiStreamCameraSourceNode (0x1b0482494, 0x1b061061c, 0x1b06107a0, 0x1b0a0862c) queries
     * copyProperty("VideoOutputConfigurations")["Metadata"][*Configuration] BEFORE setProperty. */
    return @{
        @"PrimaryScaler": alignOnly,
        @"SecondaryScaler": alignOnly,
        @"IntermediateTap": alignOnly,
        @"StillImage": alignOnly,
        @"StillImageIntermediateTap": alignOnly,
        @"StillImageRaw": alignOnly,
        @"Raw": alignOnly,
        @"ProResRaw": alignOnly,
        @"HueMap": alignOnly,
        @"Depth": alignOnly,
        @"PointCloud": alignOnly,
        @"SynthRefFusMap": alignOnly,
        @"SensorInterfaceRaw": alignOnly,
        @"SashimiRaw": alignOnly,
        @"SushiRaw": alignOnly,
        @"FocusPixelData": alignOnly,
        @"Metadata": @{
            @"HumanFullBodiesMaskConfiguration": maskCfg,
            @"HumanSkinsMaskConfiguration": maskCfg,
            @"HumanHairMaskConfiguration": maskCfg,
            @"SkyMaskConfiguration": maskCfg,
            @"FocusSegmentationMaskConfiguration": maskCfg,
            @"LightSourceMaskConfiguration": maskCfg,
            @"KeypointDescriptorDataConfiguration": kpCfg,
            @"WeightSegmentMapConfiguration": maskCfg,
            @"LTMThumbnailConfiguration": ltmCfg,
            @"PreLTMThumbnailConfiguration": thumbCfg,
            @"PostColorProcessingThumbnailConfiguration": thumbCfg,
            @"BufferPoolBytesPerRowAlignmentRequirement": @64,
            @"BufferPoolPlaneAlignmentRequirement": @4096,
        },
    };
}

static NSDictionary *fuxi_merge_output_configs(CFTypeRef existingRef, CFTypeRef incomingRef) {
    NSMutableDictionary *merged = nil;
    if (existingRef && [(__bridge id)existingRef isKindOfClass:NSDictionary.class]) {
        merged = [(__bridge NSDictionary *)existingRef mutableCopy];
    } else {
        merged = [fuxi_default_output_configs() mutableCopy];
    }
    if (!incomingRef || ![(__bridge id)incomingRef isKindOfClass:NSDictionary.class]) {
        return [merged copy];
    }
    NSDictionary *incoming = (__bridge NSDictionary *)incomingRef;
    for (id rawOutID in incoming) {
        if (![rawOutID isKindOfClass:NSString.class]) continue;
        NSString *outID = (NSString *)rawOutID;
        id newVal = incoming[outID];
        if (newVal == [NSNull null]) {
            NSDictionary *defaults = fuxi_default_output_configs();
            merged[outID] = defaults[outID] ?: @{
                @"BufferPoolBytesPerRowAlignmentRequirement": @64,
                @"BufferPoolPlaneAlignmentRequirement": @4096,
            };
            continue;
        }
        if ([newVal isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary *outDict = [merged[outID] isKindOfClass:NSDictionary.class]
                                               ? [merged[outID] mutableCopy]
                                               : [NSMutableDictionary dictionary];
            NSDictionary *inDict = (NSDictionary *)newVal;
            const bool isMetadata = [outID isEqualToString:@"Metadata"];
            if (!isMetadata && !inDict[@"BufferPool"]) {
                id oldW = outDict[@"Width"], newW = inDict[@"Width"];
                id oldH = outDict[@"Height"], newH = inDict[@"Height"];
                id oldF = outDict[@"PixelFormat"], newF = inDict[@"PixelFormat"];
                bool geomChanged = (newW && ![newW isEqual:oldW]) ||
                                   (newH && ![newH isEqual:oldH]) ||
                                   (newF && ![newF isEqual:oldF]);
                if (geomChanged) {
                    [outDict removeObjectForKey:@"BufferPool"];
                }
            }
            for (id rawSubKey in inDict) {
                if (![rawSubKey isKindOfClass:NSString.class]) continue;
                NSString *subKey = (NSString *)rawSubKey;
                id subVal = inDict[subKey];
                if (subVal == [NSNull null]) {
                    [outDict removeObjectForKey:subKey];
                    continue;
                }
                if (isMetadata && [subKey hasSuffix:@"Configuration"] && [subVal isKindOfClass:NSDictionary.class]) {
                    NSMutableDictionary *cfg = [outDict[subKey] isKindOfClass:NSDictionary.class]
                                                   ? [outDict[subKey] mutableCopy]
                                                   : [NSMutableDictionary dictionary];
                    [cfg addEntriesFromDictionary:(NSDictionary *)subVal];
                    if (!cfg[@"BufferPoolCountForCaptureStream"]) {
                        cfg[@"BufferPoolCountForCaptureStream"] = @4;
                    }
                    if (!cfg[@"BufferPoolBytesPerRowAlignmentRequirement"]) {
                        cfg[@"BufferPoolBytesPerRowAlignmentRequirement"] = @64;
                    }
                    if (!cfg[@"BufferPoolPlaneAlignmentRequirement"]) {
                        cfg[@"BufferPoolPlaneAlignmentRequirement"] = @4096;
                    }
                    if (!cfg[@"Width"]) cfg[@"Width"] = @256;
                    if (!cfg[@"Height"]) cfg[@"Height"] = @256;
                    if (!cfg[@"PixelFormat"]) {
                        const BOOL isThumb = [subKey containsString:@"Thumbnail"];
                        cfg[@"PixelFormat"] = @(isThumb ? FUXI_PIXFMT_BGRA : FUXI_PIXFMT_L008);
                    }
                    if ([subKey isEqualToString:@"KeypointDescriptorDataConfiguration"] && !cfg[@"DataBufferSize"]) {
                        cfg[@"DataBufferSize"] = @65536;
                    }
                    outDict[subKey] = [cfg copy];
                } else {
                    outDict[subKey] = subVal;
                }
            }
            if (!outDict[@"BufferPoolBytesPerRowAlignmentRequirement"]) {
                outDict[@"BufferPoolBytesPerRowAlignmentRequirement"] = @64;
            }
            if (!outDict[@"BufferPoolPlaneAlignmentRequirement"]) {
                outDict[@"BufferPoolPlaneAlignmentRequirement"] = @4096;
            }
            merged[outID] = [outDict copy];
        } else {
            merged[outID] = newVal;
        }
    }
    return [merged copy];
}

static OSStatus fuxi_stream_set_property(FuxiBaseObjectRef obj, CFStringRef key, CFTypeRef value) {
    if (!obj || !key) return kFuxiErrParam;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;
    NSString *k = (__bridge NSString *)key;
    if (!st->isFront && ([k isEqualToString:@"ZoomFactor"] || [k isEqualToString:@"FormatIndex"] ||
        [k isEqualToString:@"MaximumFrameRate"] || [k isEqualToString:@"MaximumAllowedFrameRate"]))
        fuxi_cam_log("back-config ultra=%d %s=%s",st->isUltra,k.UTF8String,value ? [(__bridge id)value description].UTF8String : "-");
    bool triggerStill = false;
    NSDictionary *stillOpts = nil;

    os_unfair_lock_lock(&st->lock);
    if (st->invalidated) {
        os_unfair_lock_unlock(&st->lock);
        return kFuxiErrInvalidated;
    }
    if ([k isEqualToString:@"FormatIndex"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            st->formatIndex = [(__bridge NSNumber *)value intValue];
        }
    } else if ([k isEqualToString:@"MinimumFrameRate"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            double v = [(__bridge NSNumber *)value doubleValue];
            if (v >= 1.0 && v <= 60.0) st->minFps = v;
        }
    } else if ([k isEqualToString:@"MaximumFrameRate"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            double v = [(__bridge NSNumber *)value doubleValue];
            if (v >= 1.0 && v <= 60.0 && st->maxFps != v) {
                st->maxFps = v;
                fuxi_retime_locked(st);
            }
        }
    } else if ([k isEqualToString:@"MaximumAllowedFrameRate"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            double v = [(__bridge NSNumber *)value doubleValue];
            if (v >= 1.0 && v <= 60.0 && st->maxAllowedFps != v) {
                st->maxAllowedFps = v;
                fuxi_retime_locked(st);
            }
        }
    } else if ([k isEqualToString:@"VideoOutputsEnabled"]) {
        fuxi_cf_replace(&st->outputsEnabled, value);
        fuxi_cam_log("stream(%s) VideoOutputsEnabled=%s",
                     st->isFront ? "Front" : "Back",
                     value ? [(__bridge id)value description].UTF8String : "(null)");
    } else if ([k isEqualToString:@"VideoOutputConfigurations"]) {
        if (!value) {
            if (st->outputConfigs) CFRelease(st->outputConfigs);
            st->outputConfigs = CFBridgingRetain(fuxi_default_output_configs());
        } else {
            NSDictionary *merged = fuxi_merge_output_configs(st->outputConfigs, value);
            if (st->outputConfigs) CFRelease(st->outputConfigs);
            st->outputConfigs = CFBridgingRetain(merged);
            NSMutableString *summary = [NSMutableString string];
            for (NSString *outID in @[ @"PrimaryScaler", @"SecondaryScaler", @"StillImage" ]) {
                id rawCfg = merged[outID];
                if ([rawCfg isKindOfClass:NSDictionary.class]) {
                    NSDictionary *cfg = (NSDictionary *)rawCfg;
                    uint32_t pf = [cfg[@"PixelFormat"] respondsToSelector:@selector(unsignedIntValue)]
                                      ? [cfg[@"PixelFormat"] unsignedIntValue]
                                      : 0u;
                    int32_t w = [cfg[@"Width"] respondsToSelector:@selector(intValue)] ? [cfg[@"Width"] intValue] : 0;
                    int32_t h = [cfg[@"Height"] respondsToSelector:@selector(intValue)] ? [cfg[@"Height"] intValue] : 0;
                    uint8_t b0 = (uint8_t)((pf >> 24) & 0xffu);
                    uint8_t b1 = (uint8_t)((pf >> 16) & 0xffu);
                    uint8_t b2 = (uint8_t)((pf >> 8) & 0xffu);
                    uint8_t b3 = (uint8_t)(pf & 0xffu);
                    id bpObj = cfg[@"BufferPool"];
                    int hasPool = (bpObj && CFGetTypeID((__bridge CFTypeRef)bpObj) == CVPixelBufferPoolGetTypeID()) ? 1 : 0;
                    [summary appendFormat:@"%s=%c%c%c%c/%dx%d(pool=%d) ",
                                          outID.UTF8String,
                                          (b0 >= 32 && b0 < 127) ? (char)b0 : '?',
                                          (b1 >= 32 && b1 < 127) ? (char)b1 : '?',
                                          (b2 >= 32 && b2 < 127) ? (char)b2 : '?',
                                          (b3 >= 32 && b3 < 127) ? (char)b3 : '?',
                                          w, h, hasPool];
                }
            }
            fuxi_cam_log("stream(%s) VideoOutputConfigurations %s",
                         st->isFront ? "Front" : "Back", summary.UTF8String);
        }
    } else if ([k isEqualToString:@"VideoOutputHandlers"]) {
        fuxi_cf_replace(&st->outputHandlers, value);
        if (value && [(__bridge id)value isKindOfClass:NSDictionary.class]) {
            NSDictionary *d = (__bridge NSDictionary *)value;
            id ps = d[@"PrimaryScaler"];
            NSString *psKeys = [ps isKindOfClass:NSDictionary.class]
                                   ? [[((NSDictionary *)ps).allKeys componentsJoinedByString:@","] copy]
                                   : @"-";
            fuxi_cam_log("stream(%s) VideoOutputHandlers outputs=[%s] PrimaryScaler=[%s]",
                         st->isFront ? "Front" : "Back",
                         [[d.allKeys componentsJoinedByString:@","] UTF8String],
                         psKeys.UTF8String);
        }
    } else if ([k isEqualToString:@"BufferPoolsByOutput"]) {
        fuxi_cf_replace(&st->bufferPools, value);
    } else if ([k isEqualToString:@"StillImageBufferQueue"]) {
        fuxi_cf_replace(&st->stillBufferQueue, value);
    } else if ([k isEqualToString:@"StillImageCaptureNow"] ||
               [k isEqualToString:@"StillImageCaptureNowAfterAutofocusTimeout"]) {
        triggerStill = true;
        if (value && [(__bridge id)value isKindOfClass:NSDictionary.class]) {
            stillOpts = [(__bridge NSDictionary *)value copy];
        }
        fuxi_cam_log("stream(%s) %s opts=%s",
                     st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"),
                     k.UTF8String, stillOpts ? stillOpts.description.UTF8String : "(null)");
    } else if ([k isEqualToString:@"VideoRecordingInProgress"]) {
        if (value && [(__bridge id)value respondsToSelector:@selector(boolValue)]) {
            st->recordingInProgress = [(__bridge id)value boolValue];
            fuxi_cam_log("VideoRecordingInProgress=%d", st->recordingInProgress);
        }
    } else if ([k isEqualToString:@"MultipleOutputSupportEnabled"]) {
        if (value && [(__bridge id)value respondsToSelector:@selector(boolValue)]) {
            st->multiOutputEnabled = [(__bridge id)value boolValue];
        }
    } else if ([k isEqualToString:@"SensorRawOutputBufferPool"] ||
               [k isEqualToString:@"SensorRawOutputBufferPools"] ||
               [k isEqualToString:@"SensorRawOutputRetainedBufferCount"] ||
               [k isEqualToString:@"SensorRawOutputRetainedBufferCounts"] ||
               [k isEqualToString:@"MaximumFrameRateForSensorRawOutputBufferPoolRequirements"] ||
               [k isEqualToString:@"SceneClassifierVersion"] ||
               [k isEqualToString:@"AEMaxGain"] ||
               [k isEqualToString:@"MemoryPoolID"] ||
               [k isEqualToString:@"ColorSpace"] ||
               [k isEqualToString:@"Streaming_YCbCrMatrix"] ||
               [k isEqualToString:@"ZoomFactor"] ||
               [k isEqualToString:@"MaxExposureDuration"] ||
               [k isEqualToString:@"ExposureMode"] ||
               [k isEqualToString:@"FocusMode"] ||
               [k isEqualToString:@"WhiteBalanceMode"] ||
               [k isEqualToString:@"FlashMode"] ||
               [k isEqualToString:@"AEStability"] ||
               [k isEqualToString:@"AEConvergenceSpeed"] ||
               [k isEqualToString:@"ExposureBias"] ||
               [k isEqualToString:@"HistogramParams"] ||
               [k isEqualToString:@"VideoStabilizationStrength"] ||
               [k isEqualToString:@"FrameMetadataEnabled"]) {
        if (!st->isFront && !st->isUltra && [k isEqualToString:@"ZoomFactor"]) {
            double z = [(__bridge id)value isKindOfClass:NSNumber.class] ?
                       [(__bridge NSNumber *)value doubleValue] : 1.0;
            // Keep the lens stable while the dial settles at the optical transition.
            st->teleActive = z >= (st->teleActive ? 3.05 : 3.2);
        }
        if (!st->extraProps) {
            st->extraProps = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                       &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
        }
        if (st->extraProps) {
            if (value) {
                CFDictionarySetValue((CFMutableDictionaryRef)st->extraProps, key, value);
            } else {
                CFDictionaryRemoveValue((CFMutableDictionaryRef)st->extraProps, key);
            }
        }
    } else {
        if (!st->extraProps) {
            st->extraProps = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                       &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
        }
        if (st->extraProps) {
            if (value) {
                CFDictionarySetValue((CFMutableDictionaryRef)st->extraProps, key, value);
            } else {
                CFDictionaryRemoveValue((CFMutableDictionaryRef)st->extraProps, key);
            }
        }
        fuxi_log_unknown_prop(st->isFront ? "StreamFront" : "StreamBack", "setProp", key);
    }
    os_unfair_lock_unlock(&st->lock);

    if (triggerStill && st->queue) {
        dispatch_queue_t q = (__bridge dispatch_queue_t)st->queue;
        CFRetain(obj);
        dispatch_async(q, ^{
            fuxi_deliver_frame(st, true, stillOpts);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                CFRelease(obj);
            });
        });
    }
    return noErr;
}

static OSStatus fuxi_stream_start(FuxiBaseObjectRef obj) {
    __atomic_fetch_add(&gCamStarts, 1, __ATOMIC_RELAXED);
    if (!obj) return kFuxiErrParam;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;

    os_unfair_lock_lock(&st->lock);
    if (st->invalidated) {
        os_unfair_lock_unlock(&st->lock);
        return kFuxiErrInvalidated;
    }
    if (st->running) {
        os_unfair_lock_unlock(&st->lock);
        return noErr;
    }
    double fps = st->maxFps > 0.0 ? st->maxFps : 30.0;
    if (fps < 1.0) fps = 1.0;
    fps = MIN(fps, st->maxAllowedFps);
    if (st->isFront && fps > 30.0) fps = 30.0;
    uint64_t intervalNs = (uint64_t)(1000000000.0 / fps);
    __atomic_store_n(&st->startFramesSent, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&st->poolDrops, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&st->noPoolDrops, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&st->fillCacheHits, 0ULL, __ATOMIC_RELAXED);
    st->running = true;
    dispatch_queue_t q = (__bridge dispatch_queue_t)st->queue;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, intervalNs, intervalNs / 10);
    dispatch_source_set_event_handler(timer, ^{
        fuxi_deliver_frame(st, false, nil);
    });
    st->timer = (void *)CFBridgingRetain(timer);
    dispatch_resume(timer);
    os_unfair_lock_unlock(&st->lock);

    fuxi_cam_log("stream(%s) START fps=%.1f", st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"), fps);
    if (gCMNotifCenter && gCMNotifPost) {
        gCMNotifPost(gCMNotifCenter(), CFSTR("StreamStarted"), obj, NULL);
    }
    return noErr;
}

static void fuxi_flush_dict_pools(NSDictionary *configs, NSDictionary *pools) {
    if ([pools isKindOfClass:NSDictionary.class]) {
        for (id key in pools) {
            id pObj = pools[key];
            if (pObj && CFGetTypeID((__bridge CFTypeRef)pObj) == CVPixelBufferPoolGetTypeID()) {
                CVPixelBufferPoolFlush((__bridge CVPixelBufferPoolRef)pObj,
                                       kCVPixelBufferPoolFlushExcessBuffers);
            }
        }
    }
    if ([configs isKindOfClass:NSDictionary.class]) {
        for (id key in configs) {
            id rawCfg = configs[key];
            if ([rawCfg isKindOfClass:NSDictionary.class]) {
                id pObj = ((NSDictionary *)rawCfg)[@"BufferPool"];
                if (pObj && CFGetTypeID((__bridge CFTypeRef)pObj) == CVPixelBufferPoolGetTypeID()) {
                    CVPixelBufferPoolFlush((__bridge CVPixelBufferPoolRef)pObj,
                                           kCVPixelBufferPoolFlushExcessBuffers);
                }
            }
        }
    }
}

static OSStatus fuxi_stream_stop(FuxiBaseObjectRef obj) {
    if (!obj) return kFuxiErrParam;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;

    NSDictionary *configsSnap = nil;
    NSDictionary *poolsSnap = nil;
    dispatch_queue_t qSnap = nil;
    os_unfair_lock_lock(&st->lock);
    bool wasRunning = st->running;
    fuxi_stream_stop_timer_locked(st);
    st->filledCacheCount = 0u;
    st->filledCacheCursor = 0u;
    configsSnap = st->outputConfigs ? [(__bridge NSDictionary *)st->outputConfigs copy] : nil;
    poolsSnap = st->bufferPools ? [(__bridge NSDictionary *)st->bufferPools copy] : nil;
    qSnap = st->queue ? (__bridge dispatch_queue_t)st->queue : nil;
    os_unfair_lock_unlock(&st->lock);

    if (wasRunning) {
        fuxi_release_live(st);
        fuxi_flush_dict_pools(configsSnap, poolsSnap);
        if (qSnap) {
            /* Also flush after any in-flight frame callback on st->queue finishes returning its buffer. */
            dispatch_async(qSnap, ^{
                fuxi_flush_dict_pools(configsSnap, poolsSnap);
            });
        }
        fuxi_cam_log("stream(%s) STOP frames=%llu (sess=%llu hits=%llu poolDrops=%llu noPool=%llu)",
                     st->isFront ? "Front-OV32C" : (st->isUltra ? "Ultra-OV13B10" : "Back-IMX800"),
                     (unsigned long long)__atomic_load_n(&st->framesSent, __ATOMIC_RELAXED),
                     (unsigned long long)__atomic_load_n(&st->startFramesSent, __ATOMIC_RELAXED),
                     (unsigned long long)__atomic_load_n(&st->fillCacheHits, __ATOMIC_RELAXED),
                     (unsigned long long)__atomic_load_n(&st->poolDrops, __ATOMIC_RELAXED),
                     (unsigned long long)__atomic_load_n(&st->noPoolDrops, __ATOMIC_RELAXED));
        if (gCMNotifCenter && gCMNotifPost) {
            gCMNotifPost(gCMNotifCenter(), CFSTR("StreamStopped"), obj, NULL);
        }
    }
    return noErr;
}

static OSStatus fuxi_stream_add_attachments(FuxiBaseObjectRef obj, CMSampleBufferRef sampleBuffer, CFDictionaryRef options) {
    (void)options;
    if (!obj || !sampleBuffer) return noErr;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return noErr;
    if (!CMGetAttachment(sampleBuffer, CFSTR("MetadataDictionary"), NULL)) {
        os_unfair_lock_lock(&st->lock);
        int32_t fmtIdx = st->formatIndex;
        double maxFps = st->maxFps;
        os_unfair_lock_unlock(&st->lock);
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        if (!CMTIME_IS_VALID(pts)) pts = CMClockGetTime(CMClockGetHostTimeClock());
        uint64_t seq = __atomic_load_n(&st->framesSent, __ATOMIC_RELAXED);
        NSMutableDictionary *meta = fuxi_make_frame_metadata(st, fmtIdx, maxFps, pts, seq, CMSampleBufferGetImageBuffer(sampleBuffer));
        CMSetAttachment(sampleBuffer, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                        kCMAttachmentMode_ShouldPropagate);
    }
    return noErr;
}

static OSStatus fuxi_stream_v3_noop(FuxiBaseObjectRef obj) {
    (void)obj;
    return noErr;
}

static const FuxiCMBaseClass kFuxiStreamBaseClass = {
    .version = 1,
    .derivedStorageSize = sizeof(FuxiStreamStorage),
    .reserved = NULL,
    .invalidate = fuxi_stream_invalidate,
    .finalize = fuxi_stream_finalize,
    .copyDebugDescription = fuxi_stream_copy_debug,
    .copyProperty = fuxi_stream_copy_property,
    .setProperty = fuxi_stream_set_property,
};

static const FuxiFigCaptureStreamClass kFuxiStreamClass = {
    .version = 3,
    .start = fuxi_stream_start,
    .stop = fuxi_stream_stop,
    .addAttachments = fuxi_stream_add_attachments,
    .v3Noop = fuxi_stream_v3_noop,
};

static const FuxiFigCaptureStreamVTable kFuxiStreamVTable = {
    .version = 0,
    .baseClass = &kFuxiStreamBaseClass,
    .stream = &kFuxiStreamClass,
};

static OSStatus fuxi_create_stream(CFAllocatorRef allocator, bool isFront, bool ultra, FuxiBaseObjectRef *outStream) {
    FuxiBaseObjectRef stream = NULL;
    OSStatus err = gCMDerivedObjectCreate(allocator, &kFuxiStreamVTable, gStreamClassID(), &stream);
    if (err != noErr || !stream) return err ? err : kFuxiErrParam;

    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(stream);
    memset(st, 0, sizeof(*st));
    st->selfRef = stream;
    st->lock = OS_UNFAIR_LOCK_INIT;
    st->isFront = isFront;
    st->isUltra = ultra;
    st->formatIndex = 0;
    st->minFps = 15.0;
    st->maxFps = 30.0;
    st->maxAllowedFps = isFront ? 30.0 : 60.0;
    st->recordingInProgress = false;
    st->multiOutputEnabled = true;
    st->portType = CFRetain(isFront ? CFSTR("PortTypeFrontSuperWide") : (ultra ? CFSTR("PortTypeBackSuperWide") : CFSTR("PortTypeBack")));
    st->supportedProps = CFBridgingRetain(fuxi_stream_supported_properties());
    st->outputConfigs = CFBridgingRetain(fuxi_default_output_configs());

    const FuxiStreamFormatSpec *table = isFront ? kFuxiFrontFormats : kFuxiBackFormats;
    const size_t count = isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                 : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
    NSMutableArray *fmts = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; ++i) {
        NSDictionary *entry = fuxi_make_format_entry(&table[i], isFront);
        if (entry && ultra) {
            NSMutableDictionary *uw=[entry mutableCopy];
            uw[@"VideoFieldOfView"]=@120.0;
            entry=uw;
        }
        if (entry) [fmts addObject:entry];
    }
    st->supportedFormats = CFBridgingRetain([fmts copy]);
    /* Exact V57AP (iPhone 17, 24A446) CMCapture.framework/V57/CameraSetup.plist DefaultSensorIDs:
     *   PortTypeBack           -> 0x0904
     *   PortTypeFrontSuperWide -> 0x0914
     * CMCaptureCore.framework (.48 0x256d8a7f2..0x256d8a810) defines the ModuleInfo keys required by
     * FigMotionProcessingUtilities.c:1893 (lensIDcf && actuatorIDcf && integratorIDcf -> -12783 if missing):
     *   ModuleActuatorID, ModuleLensID, ModuleIntegratorID (0 matches V57 FocalLengthCharacterization [0]). */
    st->moduleInfo = CFBridgingRetain(@{
        @"ModuleManufacturer": @"Fuxi",
        @"sensorID": isFront ? @0x0914 : (st->isUltra ? @0x0972 : @0x0904),
        @"SensorID": isFront ? @0x0914 : (st->isUltra ? @0x0972 : @0x0904),
        @"ModuleActuatorID": @0,
        @"ModuleLensID": @0,
        @"ModuleIntegratorID": @0,
        @"ModuleFocusID": @0,
        @"ModuleIRFilterID": @0,
        @"ModuleSerialNumberString": isFront ? @"FUXIFCAM0001" : (ultra ? @"FUXIUCAM0001" : @"FUXIBCAM0001"),
        @"SensorSerialNumberString": isFront ? @"FUXIFS0001" : (ultra ? @"FUXIUS0001" : @"FUXIBS0001"),
        @"SensorDieSerialNumberString": isFront ? @"FUXIFD0001" : (ultra ? @"FUXIUD0001" : @"FUXIBD0001"),
        @"ModuleBuildNumberString": @"1",
        @"SensorWidth": isFront ? @4896 : @4224,
        @"SensorHeight": isFront ? @4896 : @3024,
    });
    dispatch_queue_t q = dispatch_queue_create(isFront ? "org.unixnu.fuxi.camera.front" : "org.unixnu.fuxi.camera.back",
                                               DISPATCH_QUEUE_SERIAL);
    st->queue = (void *)CFBridgingRetain(q);
    *outStream = stream;
    return noErr;
}

/* ============================================================================
 * FigCaptureDevice implementation
 * ============================================================================ */
typedef struct {
    os_unfair_lock lock;
    bool invalidated;
    int32_t clientPriority;
    CFTypeRef streamArray;    /* CFArrayRef of [Back, BackSuperWide, FrontSuperWide] */
    CFTypeRef supportedProps; /* CFDictionaryRef */
    CFTypeRef extraProps;     /* CFMutableDictionaryRef */
} FuxiDeviceStorage;

static NSDictionary *fuxi_device_supported_properties(void) {
    return @{
        @"SupportedPropertiesDictionary": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"StreamArray": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"Clock": fuxi_prop_desc(@"Clock", @"ReadOnly"),
        @"FirmwareLoaded": fuxi_prop_desc(@"Boolean", @"ReadOnly"),
        @"Hidden": fuxi_prop_desc(@"Boolean", @"ReadOnly"),
        @"UniqueID": fuxi_prop_desc(@"String", @"ReadOnly"),
        @"LocalizedName": fuxi_prop_desc(@"String", @"ReadOnly"),
        @"NonLocalizedName": fuxi_prop_desc(@"String", @"ReadOnly"),
        @"SupportedISPProcessionSessionTypes": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"MemoryPoolID": fuxi_prop_desc(@"Number", @"ReadWrite"),
        @"ClientPriority": fuxi_prop_desc(@"Number", @"ReadWrite"),
    };
}

static void fuxi_device_invalidate(FuxiBaseObjectRef obj) {
    FuxiDeviceStorage *st = (FuxiDeviceStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return;
    os_unfair_lock_lock(&st->lock);
    st->invalidated = true;
    os_unfair_lock_unlock(&st->lock);
}

static void fuxi_device_finalize(FuxiBaseObjectRef obj) {
    FuxiDeviceStorage *st = (FuxiDeviceStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return;
    fuxi_device_invalidate(obj);
    if (st->streamArray) { CFRelease(st->streamArray); st->streamArray = NULL; }
    if (st->supportedProps) { CFRelease(st->supportedProps); st->supportedProps = NULL; }
    if (st->extraProps) { CFRelease(st->extraProps); st->extraProps = NULL; }
}

static CFStringRef fuxi_device_copy_debug(FuxiBaseObjectRef obj) {
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("<FuxiISPCaptureDevice %p>"), obj);
}

static OSStatus fuxi_device_copy_property(FuxiBaseObjectRef obj, CFStringRef key, CFAllocatorRef alloc, void *valueOut) {
    (void)alloc;
    if (!obj || !key || !valueOut) return kFuxiErrParam;
    FuxiDeviceStorage *st = (FuxiDeviceStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;

    os_unfair_lock_lock(&st->lock);
    if (st->invalidated) {
        os_unfair_lock_unlock(&st->lock);
        return kFuxiErrInvalidated;
    }
    CFTypeRef val = NULL;
    OSStatus err = noErr;
    NSString *k = (__bridge NSString *)key;
    if ([k isEqualToString:@"SupportedPropertiesDictionary"]) {
        val = st->supportedProps ? CFRetain(st->supportedProps) : NULL;
    } else if ([k isEqualToString:@"StreamArray"]) {
        val = st->streamArray ? CFRetain(st->streamArray) : NULL;
    } else if ([k isEqualToString:@"Clock"]) {
        val = CFRetain(CMClockGetHostTimeClock());
    } else if ([k isEqualToString:@"FirmwareLoaded"]) {
        val = CFRetain(kCFBooleanTrue);
    } else if ([k isEqualToString:@"Hidden"]) {
        val = CFRetain(kCFBooleanFalse);
    } else if ([k isEqualToString:@"UniqueID"]) {
        val = CFRetain(CFSTR("FuxiISPCameraDevice"));
    } else if ([k isEqualToString:@"LocalizedName"] || [k isEqualToString:@"NonLocalizedName"]) {
        val = CFRetain(CFSTR("Fuxi Camera"));
    } else if ([k isEqualToString:@"SupportedISPProcessionSessionTypes"]) {
        val = CFBridgingRetain(@[]);
    } else if ([k isEqualToString:@"ClientPriority"]) {
        val = CFBridgingRetain(@(st->clientPriority));
    } else if ([k isEqualToString:@"MemoryPoolID"]) {
        if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
            CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
            val = found ? CFRetain(found) : CFBridgingRetain(@0);
        } else {
            val = CFBridgingRetain(@0);
        }
    } else if (st->extraProps && CFDictionaryContainsKey((CFDictionaryRef)st->extraProps, key)) {
        CFTypeRef found = CFDictionaryGetValue((CFDictionaryRef)st->extraProps, key);
        val = found ? CFRetain(found) : NULL;
    } else {
        err = kFuxiErrNotSupported;
    }
    os_unfair_lock_unlock(&st->lock);

    if (err == noErr) {
        *(CFTypeRef *)valueOut = val;
    } else {
        fuxi_log_unknown_prop("Device", "copyProp", key);
    }
    return err;
}

static OSStatus fuxi_device_set_property(FuxiBaseObjectRef obj, CFStringRef key, CFTypeRef value) {
    if (!obj || !key) return kFuxiErrParam;
    FuxiDeviceStorage *st = (FuxiDeviceStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;
    NSString *k = (__bridge NSString *)key;

    os_unfair_lock_lock(&st->lock);
    if (st->invalidated) {
        os_unfair_lock_unlock(&st->lock);
        return kFuxiErrInvalidated;
    }
    if ([k isEqualToString:@"ClientPriority"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            st->clientPriority = [(__bridge NSNumber *)value intValue];
        }
    } else {
        if (!st->extraProps) {
            st->extraProps = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                       &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
        }
        if (st->extraProps) {
            if (value) {
                CFDictionarySetValue((CFMutableDictionaryRef)st->extraProps, key, value);
            } else {
                CFDictionaryRemoveValue((CFMutableDictionaryRef)st->extraProps, key);
            }
        }
        fuxi_log_unknown_prop("Device", "setProp", key);
    }
    os_unfair_lock_unlock(&st->lock);
    return noErr;
}

static OSStatus fuxi_device_request_control(FuxiBaseObjectRef dev, CFArrayRef streams, CFDictionaryRef options) {
    (void)dev;
    (void)streams;
    (void)options;
    return noErr;
}

static OSStatus fuxi_device_relinquish_control(FuxiBaseObjectRef dev, CFArrayRef streams, CFDictionaryRef options) {
    (void)dev;
    (void)streams;
    (void)options;
    return noErr;
}

static const FuxiCMBaseClass kFuxiDeviceBaseClass = {
    .version = 1,
    .derivedStorageSize = sizeof(FuxiDeviceStorage),
    .reserved = NULL,
    .invalidate = fuxi_device_invalidate,
    .finalize = fuxi_device_finalize,
    .copyDebugDescription = fuxi_device_copy_debug,
    .copyProperty = fuxi_device_copy_property,
    .setProperty = fuxi_device_set_property,
};

static const FuxiFigCaptureDeviceClass kFuxiDeviceClass = {
    .version = 1,
    .copySynchronizedStreamsGroupForStreams = NULL,
    .requestControlOfStreams = fuxi_device_request_control,
    .relinquishControlOfStreams = fuxi_device_relinquish_control,
};

static const FuxiFigCaptureDeviceVTable kFuxiDeviceVTable = {
    .version = 0,
    .baseClass = &kFuxiDeviceBaseClass,
    .device = &kFuxiDeviceClass,
};

/* ============================================================================
 * Path B1 runtime hooks (Redwood-aligned, minimal & surgical).
 *
 * V57 CMCapture capability plists (/System/Library/PrivateFrameworks/
 * CMCapture.framework/V57 directories containing plist files) are sanitized at build time by
 * scripts/sanitize-camera-v57.py and union-mounted via bindfs so BOTH
 * Camera.app / AVFoundation clients and cameracaptured agree on capabilities
 * with zero split-brain BWGraph _resolveFormats: (-666) mismatches.
 *
 * Only hardware-absent runtime bridges remain here:
 *   1. FigM2MController scaling bounds (no AppleM2ScalerCSCDriver kext).
 *   2. BWGNRNode/BWHDRNode/BWSISNode super-only prepare + passthrough render
 *      (legacy GNR/HDR/SIS VideoProcessor Metal bundles absent on V57).
 *   3. BWSmartFramingPerceptionSinkNode noop + BWInferenceScheduler nil-fb guard
 *      (safety net against ANE nil-framebuffer SIGSEGV).
 *   4. FigCaptureStillImageSettings qualityPrioritization -> 1 (single-frame),
 *      FigAudioCaptureConnectionConfiguration audioCaptureMode -> 1 (Stereo),
 *      VCPHEVC software HEVC ('hvc1') registration.
 *   5. Read-only BWNodeConnection / BWGraph failure diagnostics.
 * ============================================================================ */
static unsigned fuxi_zero_uint_getter(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 0u;
}

static unsigned fuxi_hook_clamp_int_property(Class cls, const char *getterName, const char *setterName, int maxVal) {
    unsigned hooked = 0;
    Method getter = class_getInstanceMethod(cls, sel_registerName(getterName));
    if (getter && class_getInstanceMethod(class_getSuperclass(cls), sel_registerName(getterName)) != getter &&
        method_getNumberOfArguments(getter) == 2) {
        const char *types = method_getTypeEncoding(getter);
        SEL getterSel = method_getName(getter);
        if (types && (types[0] == 'i' || types[0] == 'I')) {
            typedef int (*FuxiIntGetter)(id, SEL);
            FuxiIntGetter original = (FuxiIntGetter)method_getImplementation(getter);
            IMP replacement = imp_implementationWithBlock(^int(id obj) {
                int v = original(obj, getterSel);
                return (v > maxVal) ? maxVal : v;
            });
            method_setImplementation(getter, replacement);
            hooked++;
        } else if (types && (types[0] == 'q' || types[0] == 'Q')) {
            typedef long (*FuxiLongGetter)(id, SEL);
            FuxiLongGetter original = (FuxiLongGetter)method_getImplementation(getter);
            IMP replacement = imp_implementationWithBlock(^long(id obj) {
                long v = original(obj, getterSel);
                return (v > (long)maxVal) ? (long)maxVal : v;
            });
            method_setImplementation(getter, replacement);
            hooked++;
        }
    }
    if (setterName) {
        Method setter = class_getInstanceMethod(cls, sel_registerName(setterName));
        if (setter && class_getInstanceMethod(class_getSuperclass(cls), sel_registerName(setterName)) != setter &&
            method_getNumberOfArguments(setter) == 3) {
            char argType[8] = {0};
            method_getArgumentType(setter, 2, argType, sizeof(argType));
            SEL setterSel = method_getName(setter);
            if (argType[0] == 'i' || argType[0] == 'I') {
                typedef void (*FuxiIntSetter)(id, SEL, int);
                FuxiIntSetter original = (FuxiIntSetter)method_getImplementation(setter);
                IMP replacement = imp_implementationWithBlock(^(id obj, int value) {
                    original(obj, setterSel, (value > maxVal) ? maxVal : value);
                });
                method_setImplementation(setter, replacement);
                hooked++;
            } else if (argType[0] == 'q' || argType[0] == 'Q') {
                typedef void (*FuxiLongSetter)(id, SEL, long);
                FuxiLongSetter original = (FuxiLongSetter)method_getImplementation(setter);
                IMP replacement = imp_implementationWithBlock(^(id obj, long value) {
                    original(obj, setterSel, (value > (long)maxVal) ? (long)maxVal : value);
                });
                method_setImplementation(setter, replacement);
                hooked++;
            }
        }
    }
    return hooked;
}

static void fuxi_sbp_node_prepare(id self, SEL _cmd) {
    Class superCls = self ? class_getSuperclass(object_getClass(self)) : Nil;
    IMP superImp = NULL;
    while (superCls != Nil) {
        Method m = class_getInstanceMethod(superCls, _cmd);
        IMP cand = m ? method_getImplementation(m) : NULL;
        if (cand && cand != (IMP)fuxi_sbp_node_prepare) {
            superImp = cand;
            break;
        }
        superCls = class_getSuperclass(superCls);
    }
    if (superImp) {
        ((void (*)(id, SEL))superImp)(self, _cmd);
    }
}

static void fuxi_sbp_node_render(id self, SEL _cmd, CMSampleBufferRef sampleBuffer, id input) {
    (void)_cmd;
    (void)input;
    if (!self) return;
    static unsigned sPassCnt = 0;
    if (sPassCnt++ < 8) {
        fuxi_cam_log("Path B1 passthrough %s renderSampleBuffer", object_getClassName(self));
    }
    id output = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("output"));
    if (output) {
        ((void (*)(id, SEL, CMSampleBufferRef))objc_msgSend)(output, sel_registerName("emitSampleBuffer:"), sampleBuffer);
    }
}

static void fuxi_noop_render(id self, SEL _cmd, CMSampleBufferRef sampleBuffer, id input) {
    (void)self; (void)_cmd; (void)sampleBuffer; (void)input;
}

static IMP gOrigInferencePerform = NULL;

static int fuxi_inference_perform(id self, SEL _cmd, uint64_t connID,
                                  CMSampleBufferRef inputSB, CMSampleBufferRef attachSB, id skipTypes) {
    if (self) {
        Class cls = object_getClass(self);
        Ivar lockIv = class_getInstanceVariable(cls, "_connectionsLock");
        Ivar mapIv = class_getInstanceVariable(cls, "_connectionsByIdentifier");
        if (lockIv && mapIv) {
            os_unfair_lock_t lock = (os_unfair_lock_t)((char *)(__bridge void *)self + ivar_getOffset(lockIv));
            id map = object_getIvar(self, mapIv);
            id fb = nil;
            os_unfair_lock_lock(lock);
            if (map) {
                id conn = ((id (*)(id, SEL, uintptr_t))objc_msgSend)(map, sel_registerName("objectForKey:"),
                                                                     (uintptr_t)connID);
                if (conn) {
                    fb = ((id (*)(id, SEL))objc_msgSend)(conn, sel_registerName("framebuffer"));
                }
            }
            os_unfair_lock_unlock(lock);
            if (!fb) {
                static unsigned sSkipCnt = 0;
                if (sSkipCnt++ < 8) {
                    fuxi_cam_log("skipping BWInferenceScheduler performInferences (conn=%llu framebuffer=nil)",
                                 (unsigned long long)connID);
                }
                return 0;
            }
        }
    }
    return ((int (*)(id, SEL, uint64_t, CMSampleBufferRef, CMSampleBufferRef, id))gOrigInferencePerform)(
        self, _cmd, connID, inputSB, attachSB, skipTypes);
}

#define FUXI_VCP_HEVC_CFG_PATH "/System/Library/MediaCapture/vcp_hevc.cfg"

static bool fuxi_vcp_cfg_ready(void) {
    static int sReady = 0; /* 0=unknown, 1=ok, -1=absent */
    int st = __atomic_load_n(&sReady, __ATOMIC_ACQUIRE);
    if (st == 0) {
        st = (access(FUXI_VCP_HEVC_CFG_PATH, R_OK) == 0) ? 1 : -1;
        __atomic_store_n(&sReady, st, __ATOMIC_RELEASE);
    }
    return st > 0;
}

static bool fuxi_is_vcp_domain(CFStringRef ident) {
    return ident != NULL &&
           CFGetTypeID(ident) == CFStringGetTypeID() &&
           CFEqual(ident, CFSTR("com.apple.VideoProcessing"));
}

static bool fuxi_is_vcp_config_key(CFStringRef key) {
    return key != NULL &&
           CFGetTypeID(key) == CFStringGetTypeID() &&
           CFEqual(key, CFSTR("config"));
}

static CFDictionaryRef fuxi_vcp_prefs_dict(void) {
    static CFDictionaryRef sDict = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const void *k = CFSTR("config");
        const void *v = CFSTR(FUXI_VCP_HEVC_CFG_PATH);
        sDict = CFDictionaryCreate(kCFAllocatorDefault, &k, &v, 1,
                                   &kCFTypeDictionaryKeyCallBacks,
                                   &kCFTypeDictionaryValueCallBacks);
    });
    return sDict;
}

static CFArrayRef fuxi_vcp_prefs_keys(void) {
    static CFArrayRef sKeys = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const void *k = CFSTR("config");
        sKeys = CFArrayCreate(kCFAllocatorDefault, &k, 1, &kCFTypeArrayCallBacks);
    });
    return sKeys;
}

static void fuxi_log_vcp_cfg_hit(const char *via) {
    static int sLogged = 0;
    if (__atomic_exchange_n(&sLogged, 1, __ATOMIC_RELAXED) == 0) {
        fuxi_cam_log("VCPHEVC config served via %s -> %s", via, FUXI_VCP_HEVC_CFG_PATH);
    }
}

static bool fuxi_prefs_source_is_vcp(id src) {
    if (!src) return false;
    SEL domSel = sel_registerName("domainIdentifier");
    if (![src respondsToSelector:domSel]) return false;
    CFStringRef domain = ((CFStringRef (*)(id, SEL))objc_msgSend)(src, domSel);
    return fuxi_is_vcp_domain(domain);
}

/* VCPHEVC.videocodec reads com.apple.VideoProcessing via CFStringGetCStringPtr(), which
 * rejects arm64e NSTaggedPointerString keys from cfprefsd XPC (e.g. "config"). Intercept
 * CoreFoundation's internal CFPrefsSource / _CFXPreferences ObjC entrypoints in-process
 * and serve static compile-time non-tagged CFSTR("config") -> FUXI_VCP_HEVC_CFG_PATH so
 * VCPHEVC enables 8-thread WPP + fast RDO (~8.3s -> ~1s for 4032x3024 HEIC stills). */
static void fuxi_install_vcphevc_config_hooks(void) {
    if (!fuxi_vcp_cfg_ready()) {
        fuxi_cam_log("VCPHEVC config absent at %s (using slow encoder defaults)", FUXI_VCP_HEVC_CFG_PATH);
        return;
    }
    unsigned hooked = 0;
    const char *srcClasses[] = { "CFPrefsPlistSource", "CFPrefsSearchListSource" };
    SEL copyDictSel = sel_registerName("alreadylocked_copyDictionary");
    SEL copyKeysSel = sel_registerName("alreadylocked_copyKeyList");
    SEL copyValSel = sel_registerName("alreadylocked_copyValueForKey:");
    for (size_t i = 0; i < sizeof(srcClasses) / sizeof(srcClasses[0]); ++i) {
        Class cls = objc_getClass(srcClasses[i]);
        if (!cls) continue;
        Class superCls = class_getSuperclass(cls);

        Method md = class_getInstanceMethod(cls, copyDictSel);
        if (md && md != class_getInstanceMethod(superCls, copyDictSel)) {
            typedef CFDictionaryRef (*FuxiCopyDictFn)(id, SEL);
            FuxiCopyDictFn orig = (FuxiCopyDictFn)method_getImplementation(md);
            const char *cname = srcClasses[i];
            IMP repl = imp_implementationWithBlock(^CFDictionaryRef(id obj) {
                if (fuxi_prefs_source_is_vcp(obj)) {
                    CFDictionaryRef d = fuxi_vcp_prefs_dict();
                    if (d) {
                        fuxi_log_vcp_cfg_hit(cname);
                        return (CFDictionaryRef)CFRetain(d);
                    }
                }
                return orig(obj, copyDictSel);
            });
            method_setImplementation(md, repl);
            hooked++;
        }

        Method mk = class_getInstanceMethod(cls, copyKeysSel);
        if (mk && mk != class_getInstanceMethod(superCls, copyKeysSel)) {
            typedef CFArrayRef (*FuxiCopyKeysFn)(id, SEL);
            FuxiCopyKeysFn orig = (FuxiCopyKeysFn)method_getImplementation(mk);
            const char *cname = srcClasses[i];
            IMP repl = imp_implementationWithBlock(^CFArrayRef(id obj) {
                if (fuxi_prefs_source_is_vcp(obj)) {
                    CFArrayRef ks = fuxi_vcp_prefs_keys();
                    if (ks) {
                        fuxi_log_vcp_cfg_hit(cname);
                        return (CFArrayRef)CFRetain(ks);
                    }
                }
                return orig(obj, copyKeysSel);
            });
            method_setImplementation(mk, repl);
            hooked++;
        }

        Method mv = class_getInstanceMethod(cls, copyValSel);
        if (mv && mv != class_getInstanceMethod(superCls, copyValSel)) {
            typedef CFTypeRef (*FuxiCopyValFn)(id, SEL, CFStringRef);
            FuxiCopyValFn orig = (FuxiCopyValFn)method_getImplementation(mv);
            const char *cname = srcClasses[i];
            IMP repl = imp_implementationWithBlock(^CFTypeRef(id obj, CFStringRef key) {
                if (fuxi_prefs_source_is_vcp(obj) && fuxi_is_vcp_config_key(key)) {
                    fuxi_log_vcp_cfg_hit(cname);
                    return CFRetain(CFSTR(FUXI_VCP_HEVC_CFG_PATH));
                }
                return orig(obj, copyValSel, key);
            });
            method_setImplementation(mv, repl);
            hooked++;
        }
    }

    Class xprefs = objc_getClass("_CFXPreferences");
    if (xprefs) {
        SEL appValSel = sel_registerName("copyAppValueForKey:identifier:container:configurationURL:");
        Method ma = class_getInstanceMethod(xprefs, appValSel);
        if (ma) {
            typedef CFTypeRef (*FuxiCopyAppValFn)(id, SEL, CFStringRef, CFStringRef, CFStringRef, CFURLRef);
            FuxiCopyAppValFn orig = (FuxiCopyAppValFn)method_getImplementation(ma);
            IMP repl = imp_implementationWithBlock(^CFTypeRef(id obj, CFStringRef key, CFStringRef ident,
                                                              CFStringRef container, CFURLRef cfgURL) {
                if (fuxi_is_vcp_domain(ident) && fuxi_is_vcp_config_key(key)) {
                    fuxi_log_vcp_cfg_hit("_CFXPreferences.copyAppValue");
                    return CFRetain(CFSTR(FUXI_VCP_HEVC_CFG_PATH));
                }
                return orig(obj, appValSel, key, ident, container, cfgURL);
            });
            method_setImplementation(ma, repl);
            hooked++;
        }

        SEL valSel = sel_registerName("copyValueForKey:identifier:user:host:container:");
        Method mv = class_getInstanceMethod(xprefs, valSel);
        if (mv) {
            typedef CFTypeRef (*FuxiCopyValFullFn)(id, SEL, CFStringRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);
            FuxiCopyValFullFn orig = (FuxiCopyValFullFn)method_getImplementation(mv);
            IMP repl = imp_implementationWithBlock(^CFTypeRef(id obj, CFStringRef key, CFStringRef ident,
                                                              CFStringRef user, CFStringRef host, CFStringRef container) {
                if (fuxi_is_vcp_domain(ident) && fuxi_is_vcp_config_key(key)) {
                    fuxi_log_vcp_cfg_hit("_CFXPreferences.copyValue");
                    return CFRetain(CFSTR(FUXI_VCP_HEVC_CFG_PATH));
                }
                return orig(obj, valSel, key, ident, user, host, container);
            });
            method_setImplementation(mv, repl);
            hooked++;
        }
    }
    fuxi_cam_log("VCPHEVC preference hooks installed (%u methods, cfg=%s)", hooked, FUXI_VCP_HEVC_CFG_PATH);
}

static void fuxi_register_software_hevc(void) {
    fuxi_install_vcphevc_config_hooks();
    void *codec = dlopen("/System/Library/VideoCodecs/VCPHEVC.videocodec", RTLD_NOW | RTLD_LOCAL);
    void *vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_NOW | RTLD_GLOBAL);
    void *create = codec ? dlsym(codec, "HEVCVideoEncoder_CreateInstance") : NULL;
    typedef int (*FuxiVtRegFn)(uint32_t, CFDictionaryRef, void *);
    FuxiVtRegFn regFn = vt ? (FuxiVtRegFn)dlsym(vt, "VTRegisterVideoEncoderWithInfo") : NULL;
    CFStringRef *idKey = vt ? (CFStringRef *)dlsym(vt, "kVTVideoEncoderList_EncoderID") : NULL;
    CFStringRef *nameKey = vt ? (CFStringRef *)dlsym(vt, "kVTVideoEncoderList_EncoderName") : NULL;
    CFStringRef *hwKey = vt ? (CFStringRef *)dlsym(vt, "kVTVideoEncoderList_IsHardwareAccelerated") : NULL;
    if (!create || !regFn || !idKey || !nameKey || !hwKey || !*idKey || !*nameKey || !*hwKey) {
        fuxi_cam_log("VCPHEVC software HEVC encoder unavailable (codec=%p vt=%p)", codec, vt);
        return;
    }
    const void *keys[] = { *idKey, *nameKey, *hwKey };
    const void *vals[] = { CFSTR("com.apple.videotoolbox.videoencoder.hevc.vcp"),
                           CFSTR("HEVC (VCPHEVC, software)"), kCFBooleanFalse };
    CFDictionaryRef info = CFDictionaryCreate(NULL, keys, vals, 3,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    if (info) {
        int st = regFn(0x68766331u /* 'hvc1' */, info, create);
        CFRelease(info);
        fuxi_cam_log("registered VCPHEVC software HEVC encoder ('hvc1' status=%d)", st);
    }
}

typedef struct {
    double width;
    double height;
} FuxiM2MSize;

static FuxiM2MSize fuxi_m2m_max_upscale(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    FuxiM2MSize sz = { 16.0, 16.0 };
    return sz;
}

static FuxiM2MSize fuxi_m2m_max_downscale(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    FuxiM2MSize sz = { 0.0625, 0.0625 };
    return sz;
}

static uint32_t fuxi_m2m_min_dim(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 16u;
}

static void fuxi_noop_void(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

static void fuxi_uncaught_exception_handler(NSException *ex) {
    NSArray<NSString *> *syms = ex.callStackSymbols;
    NSString *top = (syms.count > 0)
        ? [[syms subarrayWithRange:NSMakeRange(0, syms.count < 6 ? syms.count : 6)] componentsJoinedByString:@" | "]
        : @"-";
    fuxi_cam_log("UNCAUGHT NSException name=%s reason=%s stack=%s",
                 ex.name.UTF8String ?: "?",
                 ex.reason.UTF8String ?: "?",
                 top.UTF8String ?: "?");
}

static IMP formatOriginal;
static uint32_t formatRead(id obj,SEL sel){
    uint32_t fmt=((uint32_t(*)(id,SEL))formatOriginal)(obj,sel);
    if(fmt==0x7c787630){
        static unsigned seen;
        if(__atomic_fetch_add(&seen,1,__ATOMIC_RELAXED)<5) fuxi_cam_log("FMT500 fallback x420");
        static _Thread_local int busy;
        if(!busy){
            busy=1;
            ((void(*)(id,SEL,uint32_t))objc_msgSend)(obj,sel_registerName("setPixelFormat:"),0x78343230);
            busy=0;
        }
        return ((uint32_t(*)(id,SEL))formatOriginal)(obj,sel);
    }
    return fmt;
}
static IMP poolOriginal;
static void *poolObserve(id obj,SEL sel) {
    static char key;
    static unsigned trials;
    if(((uint32_t(*)(id,SEL))objc_msgSend)(obj,sel_registerName("pixelFormat"))==0x78343230){
        id pool=objc_getAssociatedObject(obj,&key);
        if(!pool){
            void *orig=((void *(*)(id,SEL))poolOriginal)(obj,sel);
            if(orig) return orig;
            id vf=((id(*)(id,SEL))objc_msgSend)(obj,sel_registerName("videoFormat"));
            CMVideoDimensions d=((CMVideoDimensions(*)(id,SEL))objc_msgSend)(vf,sel_registerName("dimensions"));
            if(d.width<=0 || d.width>4096 || d.height<=0 || d.height>3072) return NULL;
            NSDictionary *attrs=@{(__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey:@{},
              (__bridge NSString*)kCVPixelBufferWidthKey:@(d.width),
              (__bridge NSString*)kCVPixelBufferHeightKey:@(d.height),
              (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey:@(0x78343230)};
            CVPixelBufferPoolRef ref=NULL;
            CVReturn rc=CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&ref);
            fuxi_cam_log("REUSE502 %dx%d create=%d",d.width,d.height,rc);
            if(rc || !ref) return NULL;
            pool=CFBridgingRelease(ref);
            objc_setAssociatedObject(obj,&key,pool,OBJC_ASSOCIATION_RETAIN);
        }
        CVPixelBufferRef pb=NULL;
        uint64_t t=mach_absolute_time();
        CVReturn rc=CVPixelBufferPoolCreatePixelBuffer(NULL,(__bridge CVPixelBufferPoolRef)pool,&pb);
        unsigned n=__atomic_add_fetch(&trials,1,__ATOMIC_RELAXED);
        if(n<4 || n%10==0) fuxi_cam_log("REUSE502 n=%u rc=%d ticks=%llu",n,rc,(unsigned long long)(mach_absolute_time()-t));
        return pb;
    }
    void *err=((void *(*)(id,SEL))poolOriginal)(obj,sel);
    static unsigned errors;
    if(!err && __atomic_fetch_add(&errors,1,__ATOMIC_RELAXED)<24) {
        uint32_t fmt=((uint32_t(*)(id,SEL))objc_msgSend)(obj,sel_registerName("pixelFormat"));
        id name=((id(*)(id,SEL))objc_msgSend)(obj,sel_registerName("videoFormat"));
        if(errors==1) {
            for(Class c=object_getClass(name);c && c!=[NSObject class];c=class_getSuperclass(c)){
                unsigned n=0; Method *l=class_copyMethodList(c,&n);
                for(unsigned i=0;i<n;i++){
                    const char *k=sel_getName(method_getName(l[i]));
                    if(strstr(k,"ixel")||strstr(k,"ormat")||strstr(k,"imensions")) fuxi_cam_log("FMT500 %s %s %s",class_getName(c),k,method_getTypeEncoding(l[i]));
                }
                free(l);
            }
        }
        fuxi_cam_log("POOLTRACE buffer=%p fmt=%08x name=%s",err,fmt,[name description].UTF8String);
    }
    return err;
}

static void fuxi_install_path_b1_hooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class vf=objc_getClass("BWVideoFormat");
        SEL getter=sel_registerName("pixelFormat");
        Method gm=class_getInstanceMethod(vf,getter);
        fuxi_cam_log("FMT500 class=%p getter=%s",vf,gm?method_getTypeEncoding(gm):"-");
        if(gm && !strcmp(method_getTypeEncoding(gm),"I16@0:8")){
            formatOriginal=method_getImplementation(gm);
            class_replaceMethod(vf,getter,(IMP)formatRead,method_getTypeEncoding(gm));
        }
        Method pool=class_getInstanceMethod(objc_getClass("BWPixelBufferPool"),sel_registerName("newPixelBuffer"));
        if(pool) {
            const char *sig=method_getTypeEncoding(pool);
            fuxi_cam_log("POOLTRACE signature=%s",sig);
            if(sig[0]=='^' && method_getNumberOfArguments(pool)==2) {
                poolOriginal=method_getImplementation(pool);
                method_setImplementation(pool,(IMP)poolObserve);
            }
        }
        NSSetUncaughtExceptionHandler(&fuxi_uncaught_exception_handler);

        /* Without Apple's hardware AppleM2ScalerCSCDriver, +[FigM2MController queryCapabilities]
         * leaves maxUpscale/maxDownscale as {0, 0}, causing BWPixelTransferNode.m:1788
         * ("supportedScalingConfiguration") to drop EVERY single preview frame before
         * VTPixelTransferSessionTransferImage ever runs. Supply standard [1/16, 16] bounds so
         * BWPixelTransferNode proceeds to VideoToolbox software/Metal transfer. */
        Class m2m = objc_getClass("FigM2MController");
        if (m2m) {
            unsigned hooked = 0;
            Method mUp = class_getClassMethod(m2m, sel_registerName("maxUpscale"));
            if (mUp) { method_setImplementation(mUp, (IMP)fuxi_m2m_max_upscale); hooked++; }
            Method mDn = class_getClassMethod(m2m, sel_registerName("maxDownscale"));
            if (mDn) { method_setImplementation(mDn, (IMP)fuxi_m2m_max_downscale); hooked++; }
            const char *dimSels[] = { "minSourceWidth", "minSourceHeight", "minDestinationWidth", "minDestinationHeight" };
            for (size_t i = 0; i < sizeof(dimSels) / sizeof(dimSels[0]); ++i) {
                Method md = class_getClassMethod(m2m, sel_registerName(dimSels[i]));
                if (md) { method_setImplementation(md, (IMP)fuxi_m2m_min_dim); hooked++; }
            }
            fuxi_cam_log("FigM2MController scaling bounds hooked (%u methods: upscale=16 downscale=0.0625 minDim=16)", hooked);
        }

        Class fmtCls = objc_getClass("FigCaptureSourceVideoFormat");
        if (fmtCls) {
            Method mSoft = class_getInstanceMethod(fmtCls, sel_registerName("configureForSoftISPSupport"));
            if (mSoft) {
                method_setImplementation(mSoft, (IMP)fuxi_noop_void);
            }
        }

        /* Path B1 (Redwood-aligned): neutralize legacy GNR/HDR/SIS VideoProcessor Metal bundles
         * so still photos pass straight through to BWPhotoEncoderNode without Apple H13/H17 Metal
         * shaders, and guard ANE-dependent BWSmartFramingPerceptionSinkNode / BWInferenceScheduler. */
        const char *passthroughNodes[] = { "BWGNRNode", "BWHDRNode", "BWSISNode" };
        SEL prepSel = sel_registerName("prepareForCurrentConfigurationToBecomeLive");
        SEL renderSel = sel_registerName("renderSampleBuffer:forInput:");
        unsigned b1Hooked = 0;
        for (size_t i = 0; i < sizeof(passthroughNodes) / sizeof(passthroughNodes[0]); ++i) {
            Class nc = objc_getClass(passthroughNodes[i]);
            if (!nc) continue;
            Method mp = class_getInstanceMethod(nc, prepSel);
            if (mp) { method_setImplementation(mp, (IMP)fuxi_sbp_node_prepare); b1Hooked++; }
            Method mr = class_getInstanceMethod(nc, renderSel);
            if (mr) { method_setImplementation(mr, (IMP)fuxi_sbp_node_render); b1Hooked++; }
        }
        Class smartFrame = objc_getClass("BWSmartFramingPerceptionSinkNode");
        if (smartFrame) {
            Method mp = class_getInstanceMethod(smartFrame, prepSel);
            if (mp) { method_setImplementation(mp, (IMP)fuxi_sbp_node_prepare); b1Hooked++; }
            Method mr = class_getInstanceMethod(smartFrame, renderSel);
            if (mr) { method_setImplementation(mr, (IMP)fuxi_noop_render); b1Hooked++; }
        }
        Class infSched = objc_getClass("BWInferenceScheduler");
        if (infSched) {
            SEL infSel = sel_registerName("performInferencesForConnection:usingInputSampleBuffer:attachingResultsToSampleBuffer:skippingInferencesWithTypes:");
            Method mi = class_getInstanceMethod(infSched, infSel);
            if (mi) {
                gOrigInferencePerform = method_getImplementation(mi);
                method_setImplementation(mi, (IMP)fuxi_inference_perform);
                b1Hooked++;
            }
        }
        Class matCfg = objc_getClass("BWMattingV2InferenceConfiguration");
        if (matCfg) {
            Method me = class_getInstanceMethod(matCfg, sel_registerName("enabledMattes"));
            if (me) { method_setImplementation(me, (IMP)fuxi_zero_uint_getter); b1Hooked++; }
        }
        Class camParams = objc_getClass("FigCaptureCameraParameters");
        if (camParams) {
            SEL schemeSel = sel_registerName("stillImageNoiseReductionAndFusionSchemeForPortType:sensorIDString:");
            Method ms = class_getInstanceMethod(camParams, schemeSel);
            if (ms) {
                typedef int (*FuxiSchemeFn)(id, SEL, id, id);
                FuxiSchemeFn origScheme = (FuxiSchemeFn)method_getImplementation(ms);
                IMP wrappedScheme = imp_implementationWithBlock(^int(id obj, id portType, id sensorID) {
                    int v = origScheme(obj, schemeSel, portType, sensorID);
                    return (v > 1) ? 1 : v;
                });
                method_setImplementation(ms, wrappedScheme);
                b1Hooked++;
            }
        }
        Class stillSettings = objc_getClass("FigCaptureStillImageSettings");
        if (stillSettings) {
            b1Hooked += fuxi_hook_clamp_int_property(stillSettings, "qualityPrioritization",
                                                     "setQualityPrioritization:", 1);
        }
        Class audioCfg = objc_getClass("FigAudioCaptureConnectionConfiguration");
        if (audioCfg) {
            b1Hooked += fuxi_hook_clamp_int_property(audioCfg, "audioCaptureMode",
                                                     "setAudioCaptureMode:", 1);
        }
        fuxi_cam_log("Path B1 runtime hooks installed (%u methods; V57 plists sanitized via bindfs)", b1Hooked);
        fuxi_register_software_hevc();

        /* Read-only BWNodeConnection & BWGraph failure diagnostics (zero mutation). */
        Class nodeConn = objc_getClass("BWNodeConnection");
        if (nodeConn) {
            SEL resSel = sel_registerName("resolveCommonBufferFormat");
            Method mr = class_getInstanceMethod(nodeConn, resSel);
            if (mr) {
                typedef BOOL (*FuxiResolveFn)(id, SEL);
                FuxiResolveFn origResolve = (FuxiResolveFn)method_getImplementation(mr);
                IMP wrappedRes = imp_implementationWithBlock(^BOOL(id connObj) {
                    BOOL ok = origResolve(connObj, resSel);
                    if (!ok) {
                        static unsigned sFailCnt = 0;
                        if (sFailCnt++ < 16) {
                            id outObj = ((id (*)(id, SEL))objc_msgSend)(connObj, sel_registerName("output"));
                            id inObj = ((id (*)(id, SEL))objc_msgSend)(connObj, sel_registerName("input"));
                            id outNode = outObj ? ((id (*)(id, SEL))objc_msgSend)(outObj, sel_registerName("node")) : nil;
                            id inNode = inObj ? ((id (*)(id, SEL))objc_msgSend)(inObj, sel_registerName("node")) : nil;
                            id outReq = outObj ? ((id (*)(id, SEL))objc_msgSend)(outObj, sel_registerName("formatRequirements")) : nil;
                            id inReq = inObj ? ((id (*)(id, SEL))objc_msgSend)(inObj, sel_registerName("formatRequirements")) : nil;
                            fuxi_cam_log("BWNodeConnection resolveCommonBufferFormat FAILED: %s -> %s | outReq=%s | inReq=%s",
                                         outNode ? object_getClassName(outNode) : "nil",
                                         inNode ? object_getClassName(inNode) : "nil",
                                         outReq ? ([outReq description].UTF8String ?: "nil") : "nil",
                                         inReq ? ([inReq description].UTF8String ?: "nil") : "nil");
                        }
                    }
                    return ok;
                });
                method_setImplementation(mr, wrappedRes);
            }
        }
        Class bwGraph = objc_getClass("BWGraph");
        if (bwGraph) {
            SEL commitSel = sel_registerName("commitConfigurationWithID:error:");
            Method mc = class_getInstanceMethod(bwGraph, commitSel);
            if (mc) {
                typedef BOOL (*FuxiCommitFn)(id, SEL, int64_t, NSError * __autoreleasing *);
                FuxiCommitFn origCommit = (FuxiCommitFn)method_getImplementation(mc);
                IMP wrapped = imp_implementationWithBlock(^BOOL(id graphObj, int64_t cfgID, NSError * __autoreleasing *errOut) {
                    @try {
                        BOOL ok = origCommit(graphObj, commitSel, cfgID, errOut);
                        if (!ok) {
                            static unsigned sCommitFail = 0;
                            if (sCommitFail++ < 16) {
                                NSError *e = errOut ? *errOut : nil;
                                fuxi_cam_log("BWGraph commitConfigurationWithID:%lld FAILED err=%ld %s",
                                             (long long)cfgID,
                                             e ? (long)e.code : 0L,
                                             e ? (e.description.UTF8String ?: "nil") : "nil");
                            }
                        }
                        return ok;
                    } @catch (NSException *ex) {
                        NSArray<NSString *> *syms = ex.callStackSymbols;
                        NSString *top = (syms.count > 0)
                            ? [[syms subarrayWithRange:NSMakeRange(0, syms.count < 8 ? syms.count : 8)] componentsJoinedByString:@" | "]
                            : @"-";
                        fuxi_cam_log("BWGraph commitConfigurationWithID:%lld EXC name=%s reason=%s",
                                     (long long)cfgID,
                                     ex.name.UTF8String ?: "?",
                                     ex.reason.UTF8String ?: "?");
                        fuxi_cam_log("BWGraph EXC stack=%s", top.UTF8String ?: "?");
                        @throw;
                    }
                });
                method_setImplementation(mc, wrapped);
            }
        }
    });
}

/* ============================================================================
 * Public entry point called by CMCapture.framework via dlsym
 * ============================================================================ */
__attribute__((visibility("default")))
OSStatus ISPCaptureDeviceCreate(CFAllocatorRef allocator, CFDictionaryRef options, CFTypeRef *deviceOut) {
    (void)options;
    if (!deviceOut) return kFuxiErrParam;
    *deviceOut = NULL;
    if (!fuxi_resolve_symbols()) return kFuxiErrNotSupported;
    fuxi_capture_diagnostic();
    fuxi_install_path_b1_hooks();

    @autoreleasepool {
        FuxiBaseObjectRef dev = NULL;
        OSStatus err = gCMDerivedObjectCreate(allocator, &kFuxiDeviceVTable, gDeviceClassID(), &dev);
        if (err != noErr || !dev) {
            fuxi_cam_log("ISPCaptureDeviceCreate CMDerivedObjectCreate(device) failed err=%d", (int)err);
            return err ? err : kFuxiErrParam;
        }
        FuxiDeviceStorage *st = (FuxiDeviceStorage *)gCMBaseObjectGetDerivedStorage(dev);
        memset(st, 0, sizeof(*st));
        st->lock = OS_UNFAIR_LOCK_INIT;
        st->supportedProps = CFBridgingRetain(fuxi_device_supported_properties());

        FuxiBaseObjectRef front = NULL;
        FuxiBaseObjectRef back = NULL, ultra = NULL;
        err = fuxi_create_stream(allocator, true, false, &front);
        if (err == noErr) err = fuxi_create_stream(allocator, false, false, &back);
        if (err == noErr) err = fuxi_create_stream(allocator, false, true, &ultra);
        if (err != noErr || !front || !back || !ultra) {
            if (ultra) CFRelease(ultra);
            if (front) CFRelease(front);
            if (back) CFRelease(back);
            CFRelease(dev);
            fuxi_cam_log("ISPCaptureDeviceCreate stream creation failed err=%d", (int)err);
            return err ? err : kFuxiErrParam;
        }
        const void *streams[3] = { back, ultra, front };
        st->streamArray = CFArrayCreate(allocator, streams, 3, &kCFTypeArrayCallBacks);
        CFRelease(front);
        CFRelease(back);
        CFRelease(ultra);

        __atomic_fetch_add(&gCamCreates, 1, __ATOMIC_RELAXED);
        *deviceOut = dev;
        fuxi_cam_log("ISPCaptureDeviceCreate OK dev=%p streams=3 (IMX800, OV13B10, OV32C)", dev);
        return noErr;
    }
}
