// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native iOS 27 (24A446) /System/Library/MediaCapture/ISP.mediacapture HAL plugin for Xiaomi 13 (fuxi).
//
// Loaded natively by cameracaptured / CMCapture.framework when the kernel publishes IOKit class
// "AppleCamera" (ProbeCameraDriverService table entry 0: "AppleCamera" ->
// "/System/Library/MediaCapture/ISP.mediacapture" -> "ISPCaptureDeviceCreate").
//
// Phase 1 (mock pipeline verification):
//   - PortTypeFront: 30 fps IOSurface-backed NV12/BGRA pure-white frames
//   - PortTypeBack:  30 fps IOSurface-backed NV12/BGRA pure-black frames
//   - Full FigCaptureDevice + FigCaptureStream CMBaseObject vtables with exact 24A446 arm64e PAC diversities.
//
// Phase 2 will swap the PortTypeFront frame producer to live frames from SM8550 qcom,cam-sensor1.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

#include "FuxiCameraFill.h"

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
    char buf[384];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (gLog) {
        os_log(gLog, "[fuxi-camera-hal] %{public}s", buf);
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
typedef struct {
    FuxiBaseObjectRef selfRef; /* unretained back-pointer */
    os_unfair_lock lock;
    bool isFront;
    bool invalidated;
    bool running;
    int32_t formatIndex;
    double minFps;
    double maxFps;
    double maxAllowedFps;
    bool multiOutputEnabled;
    uint64_t framesSent;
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

    NSArray<NSNumber *> *pixfmts = @[
        @(FUXI_PIXFMT_420F),
        @(FUXI_PIXFMT_420V),
        @(FUXI_PIXFMT_X420),
        @(FUXI_PIXFMT_XF20),
        @(FUXI_PIXFMT_X422),
        @(FUXI_PIXFMT_L008),
        @(FUXI_PIXFMT_L016),
        @(FUXI_PIXFMT_JSPP),
        @(FUXI_PIXFMT_BGRA),
        @(FUXI_PIXFMT_HDEP),
        @(FUXI_PIXFMT_FDEP),
        @(FUXI_PIXFMT_HDIS),
        @(FUXI_PIXFMT_FDIS),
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
        @"SupportedPixelFormats": pixfmts,
        @"StabilizationSupported": @YES,
        @"GeometricDistortionCorrectionSupported": @YES,
        @"StyleEngineSupported": @YES,
        @"CompressedStillImageCaptureSupported": @YES,
        @"FaceTrackingSupported": @YES,
        @"StreamingForegroundSegmentationSupported": @YES,
        @"VisionDataConfigurationSupported": @YES,
        @"BufferPoolBytesPerRowAlignmentRequirement": @64,
        @"BufferPoolPlaneAlignmentRequirement": @4096,
    };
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
            @"StillImageRaw": outCaps,
            @"Raw": outCaps,
            @"ProResRaw": outCaps,
            @"HueMap": outCaps,
            @"Depth": outCaps,
            @"PointCloud": outCaps,
            @"SynthRefFusMap": outCaps,
            @"SensorInterfaceRaw": outCaps,
            @"SashimiRaw": outCaps,
            @"SushiRaw": outCaps,
            @"FocusPixelData": outCaps,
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
        @"StillImageBufferQueue": fuxi_prop_desc(@"BufferQueue", @"ReadWrite"),
        @"MultipleOutputSupportEnabled": fuxi_prop_desc(@"Boolean", @"ReadWrite"),
        @"FocalLength": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"LensFNumber": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"PixelSize": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"SensorDimensions": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"AEMaxGain": fuxi_prop_desc(@"Number", @"ReadOnly"),
        @"WhiteBalanceGain": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"SupportedColorSpaces": fuxi_prop_desc(@"Collection", @"ReadOnly"),
        @"VideoOutputsColorInfo": fuxi_prop_desc(@"Collection", @"ReadOnly"),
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
static NSMutableDictionary *fuxi_make_frame_metadata(bool isFront, int32_t fmtIdx, double maxFps, CMTime pts, uint64_t frameNum) {
    const FuxiStreamFormatSpec *table = isFront ? kFuxiFrontFormats : kFuxiBackFormats;
    const size_t count = isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                 : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
    size_t idx = (fmtIdx >= 0 && (size_t)fmtIdx < count) ? (size_t)fmtIdx : 0u;
    const FuxiStreamFormatSpec *spec = &table[idx];
    int64_t tsNs = (pts.timescale > 0) ? (int64_t)(((__int128)pts.value * 1000000000LL) / pts.timescale) : 0;
    return [NSMutableDictionary dictionaryWithDictionary:@{
        @"PortType": isFront ? @"PortTypeFrontSuperWide" : @"PortTypeBack",
        @"SensorID": isFront ? @0x0914 : @0x0904,
        @"RawSensorWidth": @(spec->sensorW),
        @"RawSensorHeight": @(spec->sensorH),
        @"FinalCropRect": [NSMutableDictionary dictionaryWithDictionary:@{ @"X": @0.0, @"Y": @0.0, @"Width": @1.0, @"Height": @1.0 }],
        @"ExposureTime": @(1.0 / 30.0),
        @"CurrentFrameRate": @(maxFps > 0.0 ? maxFps : 30.0),
        @"Gain": @1.0,
        @"NormalizedSNR": @25.0,
        @"LuxLevel": @500,
        @"FocalLenIn35mmFilm": isFront ? @23 : @26,
        @"Timestamp": @(tsNs),
        @"FrameCount": @(frameNum),
        @"FocusPosition": @128,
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
                                                        CVPixelBufferPoolRef pool) {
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
        cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    }
    if (cr != kCVReturnSuccess || !pb) {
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

    if (CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess) {
        if (CVPixelBufferIsPlanar(pb) && CVPixelBufferGetPlaneCount(pb) >= 2) {
            uint8_t *yPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
            size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
            uint8_t *uvPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
            size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
            if (fuxi_camera_is_10bit_biplanar(actualFmt)) {
                fuxi_camera_fill_nv12_10bit(yPlane, yStride, uvPlane, uvStride,
                                            actualW, actualH, actualFmt, st->isFront ? 1 : 0);
            } else {
                fuxi_camera_fill_nv12(yPlane, yStride, uvPlane, uvStride,
                                      actualW, actualH, actualFmt, st->isFront ? 1 : 0);
            }
        } else {
            uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
            size_t stride = CVPixelBufferGetBytesPerRow(pb);
            if (actualFmt == FUXI_PIXFMT_BGRA && stride >= (size_t)actualW * 4u) {
                fuxi_camera_fill_bgra(base, stride, actualW, actualH, st->isFront ? 1 : 0);
            } else if (base && stride > 0 && actualH > 0) {
                memset(base, st->isFront ? 0xFF : 0x00, stride * (size_t)actualH);
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }

    int32_t cs = 0;
    if ([cfg isKindOfClass:NSDictionary.class] && [cfg[@"ColorSpace"] respondsToSelector:@selector(intValue)]) {
        cs = [cfg[@"ColorSpace"] intValue];
    }
    NSDictionary *colorInfo = fuxi_color_info_for_params(outputID ?: @"PrimaryScaler", actualFmt,
                                                         (int32_t)actualW, (int32_t)actualH, cs);
    CVBufferSetAttachments(pb, (__bridge CFDictionaryRef)colorInfo, kCVAttachmentMode_ShouldPropagate);
    return pb;
}

static void fuxi_deliver_frame(FuxiStreamStorage *st, bool stillOnly) {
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
    maxFps = st->maxFps;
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
            if (!stillOnly && enabled && enabled[outID]) {
                id enObj = enabled[outID];
                if ([enObj respondsToSelector:@selector(boolValue)] && ![enObj boolValue]) continue;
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

            CVPixelBufferRef pb = fuxi_create_filled_pixel_buffer(st, outID, cfg, pool);
            if (!pb) continue;

            uint64_t seq = __atomic_load_n(&st->framesSent, __ATOMIC_RELAXED) + 1ULL;
            NSMutableDictionary *meta = fuxi_make_frame_metadata(st->isFront, fmtIdx, maxFps, pts, seq);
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
                        .duration = CMTimeMake(1, 30),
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
            CFRelease(pb);

            if (sentThisOut) {
                delivered = true;
                uint64_t n = __atomic_add_fetch(&st->framesSent, 1ULL, __ATOMIC_RELAXED);
                if (n == 1 || (n % 300ULL) == 0) {
                    fuxi_cam_log("stream(%s) delivered frame #%llu out=%s still=%d",
                                 st->isFront ? "Front-WHITE" : "Back-BLACK",
                                 (unsigned long long)n, outID.UTF8String ?: "?", stillOnly ? 1 : 0);
                }
            }
        }
    }

    if (stillOnly && stillQ) {
        if (!delivered) {
            CVPixelBufferRef pb = fuxi_create_filled_pixel_buffer(st, @"StillImage", nil, NULL);
            if (pb) {
                uint64_t seq = __atomic_load_n(&st->framesSent, __ATOMIC_RELAXED) + 1ULL;
                NSMutableDictionary *meta = fuxi_make_frame_metadata(st->isFront, fmtIdx, maxFps, pts, seq);
                CVBufferSetAttachment(pb, CFSTR("MetadataDictionary"), (__bridge CFDictionaryRef)meta,
                                      kCVAttachmentMode_ShouldPropagate);
                CMVideoFormatDescriptionRef fdesc = NULL;
                if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fdesc) == noErr && fdesc) {
                    CMSampleTimingInfo timing = {
                        .duration = CMTimeMake(1, 30),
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
                                     st->isFront ? "Front-WHITE" : "Back-BLACK");
                    }
                    CFRelease(fdesc);
                }
                CFRelease(pb);
            }
        }
        CFRelease(stillQ);
    }
}

static void fuxi_stream_stop_timer_locked(FuxiStreamStorage *st) {
    if (st->timer) {
        dispatch_source_t t = (dispatch_source_t)CFBridgingRelease(st->timer);
        st->timer = NULL;
        dispatch_source_cancel(t);
    }
    st->running = false;
}

static void fuxi_stream_invalidate(FuxiBaseObjectRef obj) {
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return;
    os_unfair_lock_lock(&st->lock);
    st->invalidated = true;
    fuxi_stream_stop_timer_locked(st);
    os_unfair_lock_unlock(&st->lock);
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
                                    obj, (st && st->isFront) ? "Front-WHITE" : "Back-BLACK");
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
        val = CFBridgingRetain(st->isFront ? @0x0914 : @0x0904);
    } else if ([k isEqualToString:@"FocalLength"]) {
        val = CFBridgingRetain(st->isFront ? @(2.22f) : @(4.25f));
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
        val = CFBridgingRetain(@(16.0f));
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
    } else if ([k isEqualToString:@"StyleEngineConfigurations"]) {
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
        val = CFBridgingRetain(st->isFront ? @1 : @0);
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
               [k isEqualToString:@"VideoStabilizationStrength"]) {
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
        if ([newVal isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary *outDict = [merged[outID] isKindOfClass:NSDictionary.class]
                                               ? [merged[outID] mutableCopy]
                                               : [NSMutableDictionary dictionary];
            NSDictionary *inDict = (NSDictionary *)newVal;
            const bool isMetadata = [outID isEqualToString:@"Metadata"];
            for (id rawSubKey in inDict) {
                if (![rawSubKey isKindOfClass:NSString.class]) continue;
                NSString *subKey = (NSString *)rawSubKey;
                id subVal = inDict[subKey];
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
    bool triggerStill = false;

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
            if (v >= 1.0 && v <= 60.0) st->maxFps = v;
        }
    } else if ([k isEqualToString:@"MaximumAllowedFrameRate"]) {
        if (value && [(__bridge id)value isKindOfClass:NSNumber.class]) {
            double v = [(__bridge NSNumber *)value doubleValue];
            if (v >= 1.0 && v <= 60.0) st->maxAllowedFps = v;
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
                    [summary appendFormat:@"%s=%c%c%c%c/%dx%d ",
                                          outID.UTF8String,
                                          (b0 >= 32 && b0 < 127) ? (char)b0 : '?',
                                          (b1 >= 32 && b1 < 127) ? (char)b1 : '?',
                                          (b2 >= 32 && b2 < 127) ? (char)b2 : '?',
                                          (b3 >= 32 && b3 < 127) ? (char)b3 : '?',
                                          w, h];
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
    } else if ([k isEqualToString:@"StillImageCaptureNow"]) {
        triggerStill = true;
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
               [k isEqualToString:@"ColorSpace"] ||
               [k isEqualToString:@"Streaming_YCbCrMatrix"] ||
               [k isEqualToString:@"ZoomFactor"] ||
               [k isEqualToString:@"MaxExposureDuration"] ||
               [k isEqualToString:@"ExposureMode"] ||
               [k isEqualToString:@"FocusMode"] ||
               [k isEqualToString:@"WhiteBalanceMode"] ||
               [k isEqualToString:@"VideoStabilizationStrength"] ||
               [k isEqualToString:@"FrameMetadataEnabled"]) {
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
            fuxi_deliver_frame(st, true);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                CFRelease(obj);
            });
        });
    }
    return noErr;
}

static OSStatus fuxi_stream_start(FuxiBaseObjectRef obj) {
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
    if (fps > 30.0) fps = 30.0;
    uint64_t intervalNs = (uint64_t)(1000000000.0 / fps);
    st->running = true;
    dispatch_queue_t q = (__bridge dispatch_queue_t)st->queue;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, intervalNs, intervalNs / 10);
    dispatch_source_set_event_handler(timer, ^{
        fuxi_deliver_frame(st, false);
    });
    st->timer = (void *)CFBridgingRetain(timer);
    dispatch_resume(timer);
    os_unfair_lock_unlock(&st->lock);

    fuxi_cam_log("stream(%s) START fps=%.1f", st->isFront ? "Front-WHITE" : "Back-BLACK", fps);
    if (gCMNotifCenter && gCMNotifPost) {
        gCMNotifPost(gCMNotifCenter(), CFSTR("StreamStarted"), obj, NULL);
    }
    return noErr;
}

static OSStatus fuxi_stream_stop(FuxiBaseObjectRef obj) {
    if (!obj) return kFuxiErrParam;
    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(obj);
    if (!st) return kFuxiErrParam;

    os_unfair_lock_lock(&st->lock);
    bool wasRunning = st->running;
    fuxi_stream_stop_timer_locked(st);
    os_unfair_lock_unlock(&st->lock);

    if (wasRunning) {
        fuxi_cam_log("stream(%s) STOP frames=%llu",
                     st->isFront ? "Front-WHITE" : "Back-BLACK",
                     (unsigned long long)__atomic_load_n(&st->framesSent, __ATOMIC_RELAXED));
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
        NSMutableDictionary *meta = fuxi_make_frame_metadata(st->isFront, fmtIdx, maxFps, pts, seq);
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

static OSStatus fuxi_create_stream(CFAllocatorRef allocator, bool isFront, FuxiBaseObjectRef *outStream) {
    FuxiBaseObjectRef stream = NULL;
    OSStatus err = gCMDerivedObjectCreate(allocator, &kFuxiStreamVTable, gStreamClassID(), &stream);
    if (err != noErr || !stream) return err ? err : kFuxiErrParam;

    FuxiStreamStorage *st = (FuxiStreamStorage *)gCMBaseObjectGetDerivedStorage(stream);
    memset(st, 0, sizeof(*st));
    st->selfRef = stream;
    st->lock = OS_UNFAIR_LOCK_INIT;
    st->isFront = isFront;
    st->formatIndex = 0;
    st->minFps = 15.0;
    st->maxFps = 30.0;
    st->maxAllowedFps = 30.0;
    st->multiOutputEnabled = true;
    st->portType = CFRetain(isFront ? CFSTR("PortTypeFrontSuperWide") : CFSTR("PortTypeBack"));
    st->supportedProps = CFBridgingRetain(fuxi_stream_supported_properties());
    st->outputConfigs = CFBridgingRetain(fuxi_default_output_configs());

    const FuxiStreamFormatSpec *table = isFront ? kFuxiFrontFormats : kFuxiBackFormats;
    const size_t count = isFront ? (sizeof(kFuxiFrontFormats) / sizeof(kFuxiFrontFormats[0]))
                                 : (sizeof(kFuxiBackFormats) / sizeof(kFuxiBackFormats[0]));
    NSMutableArray *fmts = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; ++i) {
        NSDictionary *entry = fuxi_make_format_entry(&table[i], isFront);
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
        @"sensorID": isFront ? @0x0914 : @0x0904,
        @"SensorID": isFront ? @0x0914 : @0x0904,
        @"ModuleActuatorID": @0,
        @"ModuleLensID": @0,
        @"ModuleIntegratorID": @0,
        @"ModuleFocusID": @0,
        @"ModuleIRFilterID": @0,
        @"ModuleSerialNumberString": isFront ? @"FUXIFCAM0001" : @"FUXIBCAM0001",
        @"SensorSerialNumberString": isFront ? @"FUXIFS0001" : @"FUXIBS0001",
        @"SensorDieSerialNumberString": isFront ? @"FUXIFD0001" : @"FUXIBD0001",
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
    CFTypeRef streamArray;    /* CFArrayRef of [FrontStream, BackStream] */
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
 * Smart Style (Photographic Styles) rendering is not supported on this mock ISP.
 *
 * V57 AVCaptureSession.plist advertises SmartStyleRenderingSupported=YES in
 * MultiStream/AVCaptureDeviceFormats/Common, so Camera.app requests
 * smartStyleRenderingEnabled. FigCaptureCameraSourcePipeline (CMCapture 0x1b048c2fc:
 * cfg[0x14c]==1 && cfg[0x20]!=3 -> sub_1b048fe00) then builds BWSmartStyleLearningNode,
 * whose -_initVMRefinerInference needs the OTA-only ANSTKit VMRefiner model and fails
 * (preparationStatus=-31701 -> BWSmartStyleLearningNode.m:476 -12780 -> graph -12786),
 * so the session never starts and Camera.app loops on runtime-error recovery until it
 * aborts. Inside cameracaptured (the only process that loads this plugin) the server-side
 * capture configuration objects answer smartStyle*Enabled = NO, which is the graph an
 * iPhone without Photographic Styles builds.
 * ============================================================================ */
static BOOL fuxi_smart_style_off_getter(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static unsigned fuxi_hook_bool_property(Class cls, const char *getterName, const char *setterName) {
    unsigned hooked = 0;
    Method getter = class_getInstanceMethod(cls, sel_registerName(getterName));
    if (getter && class_getInstanceMethod(class_getSuperclass(cls), sel_registerName(getterName)) != getter) {
        const char *types = method_getTypeEncoding(getter);
        if (types && (types[0] == 'B' || types[0] == 'c') && method_getNumberOfArguments(getter) == 2) {
            method_setImplementation(getter, (IMP)fuxi_smart_style_off_getter);
            hooked++;
        }
    }
    Method setter = class_getInstanceMethod(cls, sel_registerName(setterName));
    if (setter && class_getInstanceMethod(class_getSuperclass(cls), sel_registerName(setterName)) != setter &&
        method_getNumberOfArguments(setter) == 3) {
        typedef void (*FuxiBoolSetter)(id, SEL, BOOL);
        FuxiBoolSetter original = (FuxiBoolSetter)method_getImplementation(setter);
        SEL setterSel = method_getName(setter);
        IMP replacement = imp_implementationWithBlock(^(id obj, BOOL value) {
            (void)value;
            original(obj, setterSel, NO);
        });
        method_setImplementation(setter, replacement);
        hooked++;
    }
    return hooked;
}

static void fuxi_disable_smart_style_rendering(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unsigned classCount = 0, hooked = 0, touched = 0;
        Class __unsafe_unretained *classes = objc_copyClassList(&classCount);
        for (unsigned i = 0; classes && i < classCount; i++) {
            const char *name = class_getName(classes[i]);
            if (!name || !(strncmp(name, "FigCapture", 10) == 0 || strncmp(name, "BW", 2) == 0 ||
                           strncmp(name, "CMCapture", 9) == 0)) {
                continue;
            }
            unsigned n = fuxi_hook_bool_property(classes[i], "smartStyleRenderingEnabled",
                                                 "setSmartStyleRenderingEnabled:");
            n += fuxi_hook_bool_property(classes[i], "smartStyleReversibilityEnabled",
                                         "setSmartStyleReversibilityEnabled:");
            if (n) {
                hooked += n;
                if (touched++ < 8) fuxi_cam_log("smart-style off: %s (%u methods)", name, n);
            }
        }
        free(classes);
        fuxi_cam_log("smart-style off: %u methods in %u classes (scanned %u)", hooked, touched, classCount);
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
    fuxi_disable_smart_style_rendering();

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
        FuxiBaseObjectRef back = NULL;
        err = fuxi_create_stream(allocator, true, &front);
        if (err == noErr) err = fuxi_create_stream(allocator, false, &back);
        if (err != noErr || !front || !back) {
            if (front) CFRelease(front);
            if (back) CFRelease(back);
            CFRelease(dev);
            fuxi_cam_log("ISPCaptureDeviceCreate stream creation failed err=%d", (int)err);
            return err ? err : kFuxiErrParam;
        }
        const void *streams[2] = { front, back };
        st->streamArray = CFArrayCreate(allocator, streams, 2, &kCFTypeArrayCallBacks);
        CFRelease(front);
        CFRelease(back);

        *deviceOut = dev;
        fuxi_cam_log("ISPCaptureDeviceCreate OK dev=%p streams=2 (Front=WHITE, Back=BLACK)", dev);
        return noErr;
    }
}
