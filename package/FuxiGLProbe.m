// SPDX-License-Identifier: GPL-2.0-only
// fuxi round 209 probe: what a third-party player (bilibili, ijkplayer over OpenGL ES) gets back from OpenGL ES and CoreVideo.
// Injected by the kernel (fuxi-appleid-compat-inject.patch) into bili-universal only; every result is os_log'd ("fuxi-gl ...")
// for fuxi-logdump, the first 80 of each kind and then every 500th. Interposes C entry points, swizzles EAGLContext.
#import <Foundation/Foundation.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES3/gl.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#include <xpc/xpc.h>
#include <stdatomic.h>

enum { KContext, KCurrent, KStorage, KPresent, KFbStatus, KGlTexCache, KGlTexCacheCreate, KMtlTex, KError, KVtCreate, KVtOut, KEnqueue, KLayer, KSync, KXpc, KCount };
static _Atomic unsigned gCounts[KCount];
static bool turn(int kind) {unsigned n = atomic_fetch_add(&gCounts[kind], 1) + 1; return n <= (kind == KXpc ? 400u : 80u) || n % 500 == 0;}
#define PLOG(kind, fmt, ...) do {if (turn(kind)) os_log(OS_LOG_DEFAULT, "fuxi-gl " fmt, ##__VA_ARGS__);} while (0)

#define INTERPOSE(replacement, original) \
    __attribute__((used)) static const struct {const void *r; const void *o;} _interpose_##original \
    __attribute__((section("__DATA,__interpose"))) = {(const void *)(unsigned long)&replacement, (const void *)(unsigned long)&original}

static CVReturn probe_CVOpenGLESTextureCacheCreate(CFAllocatorRef a, CFDictionaryRef c, CVEAGLContext ctx, CFDictionaryRef t, CVOpenGLESTextureCacheRef *out)
{
    CVReturn r = CVOpenGLESTextureCacheCreate(a, c, ctx, t, out);
    PLOG(KGlTexCacheCreate, "glcache create ctx %p -> %d cache %p", ctx, r, out ? *out : NULL);
    return r;
}
INTERPOSE(probe_CVOpenGLESTextureCacheCreate, CVOpenGLESTextureCacheCreate);

static CVReturn probe_CVOpenGLESTextureCacheCreateTextureFromImage(CFAllocatorRef a, CVOpenGLESTextureCacheRef cache, CVImageBufferRef image,
    CFDictionaryRef attrs, GLenum target, GLint internalFormat, GLsizei w, GLsizei h, GLenum format, GLenum type, size_t plane, CVOpenGLESTextureRef *out)
{
    // r269: the error left by the app's own calls before this one, apart from the error this call raises
    const GLenum before = glGetError();
    CVReturn r = CVOpenGLESTextureCacheCreateTextureFromImage(a, cache, image, attrs, target, internalFormat, w, h, format, type, plane, out);
    IOSurfaceRef s = image ? CVPixelBufferGetIOSurface(image) : NULL;
    PLOG(KGlTexCache, "glcache tex plane %zu %dx%d ifmt %#x fmt %#x type %#x pb fmt %08x surf %u seed %u -> %d name %u before %#x glerr %#x", plane, w, h,
         internalFormat, format, type, image ? CVPixelBufferGetPixelFormatType(image) : 0, s ? IOSurfaceGetID(s) : 0, s ? IOSurfaceGetSeed(s) : 0, r,
         (r == 0 && out && *out) ? CVOpenGLESTextureGetName(*out) : 0, before, glGetError());
    return r;
}
INTERPOSE(probe_CVOpenGLESTextureCacheCreateTextureFromImage, CVOpenGLESTextureCacheCreateTextureFromImage);

static CVReturn probe_CVMetalTextureCacheCreateTextureFromImage(CFAllocatorRef a, CVMetalTextureCacheRef cache, CVImageBufferRef image,
    CFDictionaryRef attrs, MTLPixelFormat pf, size_t w, size_t h, size_t plane, CVMetalTextureRef *out)
{
    CVReturn r = CVMetalTextureCacheCreateTextureFromImage(a, cache, image, attrs, pf, w, h, plane, out);
    PLOG(KMtlTex, "mtlcache tex plane %zu %zux%zu pf %lu pb fmt %08x -> %d", plane, w, h, (unsigned long)pf,
         image ? CVPixelBufferGetPixelFormatType(image) : 0, r);
    return r;
}
INTERPOSE(probe_CVMetalTextureCacheCreateTextureFromImage, CVMetalTextureCacheCreateTextureFromImage);

static void pfDump(void);
static GLenum probe_glCheckFramebufferStatus(GLenum target)
{
    GLenum r = glCheckFramebufferStatus(target);
    if (r == GL_FRAMEBUFFER_COMPLETE) {PLOG(KFbStatus, "fbstatus %#x -> complete", target); return r;}
    // round 216: name every attachment of the refused framebuffer (type, object, and for renderbuffers format and size)
    GLint fbo = 0; glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
    static const GLenum att[] = {GL_COLOR_ATTACHMENT0, GL_COLOR_ATTACHMENT1, GL_DEPTH_ATTACHMENT, GL_STENCIL_ATTACHMENT};
    static const char *const an[] = {"c0", "c1", "d", "s"};
    char desc[400] = {}; size_t at = 0;
    GLint prevRb = 0; glGetIntegerv(GL_RENDERBUFFER_BINDING, &prevRb);
    for (unsigned i = 0; i < 4; ++i) {
        GLint type = 0, name = 0, level = 0, w = 0, h = 0, fmt = 0, samples = 0;
        glGetFramebufferAttachmentParameteriv(target, att[i], GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &type);
        if (!type) continue;
        glGetFramebufferAttachmentParameteriv(target, att[i], GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &name);
        if (type == GL_RENDERBUFFER) {
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)name);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &fmt);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_SAMPLES, &samples);
        } else if (type == GL_TEXTURE) {
            glGetFramebufferAttachmentParameteriv(target, att[i], GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL, &level);
        }
        at += (size_t)snprintf(desc + at, sizeof desc - at, " %s:%s#%d fmt %#x %dx%d ms%d lv%d", an[i],
                               type == GL_RENDERBUFFER ? "rb" : type == GL_TEXTURE ? "tex" : "?", name, fmt, w, h, samples, level);
        if (at >= sizeof desc) break;
    }
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prevRb);
    static int dumped; if (!dumped++) pfDump();
    PLOG(KFbStatus, "fbstatus %#x fbo %d -> %#x glerr %#x%{public}s", target, fbo, r, glGetError(), desc);
    return r;
}
INTERPOSE(probe_glCheckFramebufferStatus, glCheckFramebufferStatus);

// ---- EAGLContext ----
static IMP oInitApi, oInitShare, oSetCurrent, oStorage, oPresent;
static id pInitApi(id self, SEL s, EAGLRenderingAPI api)
{
    id r = ((id (*)(id, SEL, EAGLRenderingAPI))oInitApi)(self, s, api);
    PLOG(KContext, "context api %lu -> %p", (unsigned long)api, r);
    return r;
}
static id pInitShare(id self, SEL s, EAGLRenderingAPI api, EAGLSharegroup *g)
{
    id r = ((id (*)(id, SEL, EAGLRenderingAPI, EAGLSharegroup *))oInitShare)(self, s, api, g);
    PLOG(KContext, "context api %lu share %p -> %p", (unsigned long)api, g, r);
    return r;
}
static BOOL pSetCurrent(id cls, SEL s, EAGLContext *c)
{
    BOOL r = ((BOOL (*)(id, SEL, EAGLContext *))oSetCurrent)(cls, s, c);
    if (!r || !c) PLOG(KCurrent, "setCurrent %p -> %d", c, r);
    return r;
}
static BOOL pStorage(id self, SEL s, NSUInteger target, id<EAGLDrawable> drawable)
{
    BOOL r = ((BOOL (*)(id, SEL, NSUInteger, id))oStorage)(self, s, target, drawable);
    CALayer *layer = (CALayer *)drawable;
    GLint w = 0, h = 0;
    if (r) {glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w); glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);}
    PLOG(KStorage, "storage %#lx layer %s %.0fx%.0f scale %.1f -> %d rb %dx%d glerr %#x", (unsigned long)target,
         layer ? object_getClassName(layer) : "nil", layer.bounds.size.width, layer.bounds.size.height, layer.contentsScale, r, w, h, glGetError());
    return r;
}
static BOOL pPresent(id self, SEL s, NSUInteger target)
{
    BOOL r = ((BOOL (*)(id, SEL, NSUInteger))oPresent)(self, s, target);
    PLOG(KPresent, "present %#lx -> %d glerr %#x", (unsigned long)target, r, glGetError());
    return r;
}
static void swizzle(Class c, SEL s, IMP n, IMP *o)
{
    Method m = class_getInstanceMethod(c, s);
    if (m) *o = method_setImplementation(m, n);
    else os_log(OS_LOG_DEFAULT, "fuxi-gl no method %{public}s", sel_getName(s));
}



// ---- round 210: which mach services the app connects to (the "[0x...] failed to do a bootstrap look-up" lines name the connection) ----
// The iOS SDK marks it unavailable; libxpc exports it all the same.
extern xpc_connection_t fuxi_xpc_mach(const char *name, dispatch_queue_t q, uint64_t flags) __asm__("_xpc_connection_create_mach_service");
static xpc_connection_t probe_xpc_connection_create_mach_service(const char *name, dispatch_queue_t q, uint64_t flags)
{
    xpc_connection_t c = fuxi_xpc_mach(name, q, flags);
    PLOG(KXpc, "xpc mach [%p] %{public}s flags %#llx", c, name ? name : "-", flags);
    return c;
}
INTERPOSE(probe_xpc_connection_create_mach_service, fuxi_xpc_mach);
static xpc_connection_t probe_xpc_connection_create(const char *name, dispatch_queue_t q)
{
    xpc_connection_t c = xpc_connection_create(name, q);
    PLOG(KXpc, "xpc service [%p] %{public}s", c, name ? name : "-");
    return c;
}
INTERPOSE(probe_xpc_connection_create, xpc_connection_create);

// ---- round 210: VideoToolbox output, AVSampleBufferDisplayLayer / VideoRenderer, the render synchronizer ----
struct VtWrap {VTDecompressionOutputCallback cb; void *refcon;};
static void vtOut(void *refcon, void *frameRefcon, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime pts, CMTime dur)
{
    struct VtWrap *w = refcon;
    IOSurfaceRef s = image ? CVPixelBufferGetIOSurface(image) : NULL;
    PLOG(KVtOut, "vt out status %d flags %#x pts %lld/%d (%.3f) image %p fmt %08x %zux%zu surf %u", (int)status, (unsigned)flags, pts.value, pts.timescale,
         CMTimeGetSeconds(pts), image, image ? CVPixelBufferGetPixelFormatType(image) : 0, image ? CVPixelBufferGetWidth(image) : 0,
         image ? CVPixelBufferGetHeight(image) : 0, s ? IOSurfaceGetID(s) : 0);
    if (w->cb) w->cb(w->refcon, frameRefcon, status, flags, image, pts, dur);
}
static OSStatus probe_VTDecompressionSessionCreate(CFAllocatorRef a, CMVideoFormatDescriptionRef desc, CFDictionaryRef spec, CFDictionaryRef attrs,
    const VTDecompressionOutputCallbackRecord *cbRecord, VTDecompressionSessionRef *out)
{
    VTDecompressionOutputCallbackRecord rec = {0}, *use = (VTDecompressionOutputCallbackRecord *)cbRecord;
    if (cbRecord && cbRecord->decompressionOutputCallback) {
        struct VtWrap *w = malloc(sizeof *w);   // kept for the session's life (a probe)
        w->cb = cbRecord->decompressionOutputCallback; w->refcon = cbRecord->decompressionOutputRefCon;
        rec.decompressionOutputCallback = vtOut; rec.decompressionOutputRefCon = w; use = &rec;
    }
    OSStatus r = VTDecompressionSessionCreate(a, desc, spec, attrs, use, out);
    CMVideoDimensions d = desc ? CMVideoFormatDescriptionGetDimensions(desc) : (CMVideoDimensions){0, 0};
    PLOG(KVtCreate, "vt create %dx%d codec %08x cb %d -> %d attrs %{public}@", d.width, d.height, desc ? (unsigned)CMFormatDescriptionGetMediaSubType(desc) : 0,
         cbRecord != NULL, (int)r, attrs ? [(__bridge NSDictionary *)attrs description] : @"-");
    return r;
}
INTERPOSE(probe_VTDecompressionSessionCreate, VTDecompressionSessionCreate);

static NSHashTable *gLayers;
static void noteSample(const char *who, id target, CMSampleBufferRef sb)
{
    CMTime pts = sb ? CMSampleBufferGetPresentationTimeStamp(sb) : kCMTimeInvalid;
    CVImageBufferRef image = sb ? CMSampleBufferGetImageBuffer(sb) : NULL;
    CFArrayRef att = sb ? CMSampleBufferGetSampleAttachmentsArray(sb, false) : NULL;
    CFDictionaryRef a0 = (att && CFArrayGetCount(att)) ? CFArrayGetValueAtIndex(att, 0) : NULL;
    int now = a0 && CFDictionaryContainsKey(a0, kCMSampleAttachmentKey_DisplayImmediately), no = a0 && CFDictionaryContainsKey(a0, kCMSampleAttachmentKey_DoNotDisplay);
    PLOG(KEnqueue, "%{public}s %p enqueue pts %lld/%d (%.3f) image %p fmt %08x %zux%zu immediate %d donot %d valid %d", who, target, pts.value, pts.timescale,
         CMTimeGetSeconds(pts), image, image ? CVPixelBufferGetPixelFormatType(image) : 0, image ? CVPixelBufferGetWidth(image) : 0,
         image ? CVPixelBufferGetHeight(image) : 0, now, no, sb ? CMSampleBufferIsValid(sb) : 0);
    @synchronized ([NSObject class]) {if (!gLayers) gLayers = [NSHashTable weakObjectsHashTable]; [gLayers addObject:target];}
}
static IMP oLayerEnqueue, oRendererEnqueue, oSyncRate;
static void pLayerEnqueue(id self, SEL s, CMSampleBufferRef sb) {noteSample("layer", self, sb); ((void (*)(id, SEL, CMSampleBufferRef))oLayerEnqueue)(self, s, sb);}
static void pRendererEnqueue(id self, SEL s, CMSampleBufferRef sb) {noteSample("renderer", self, sb); ((void (*)(id, SEL, CMSampleBufferRef))oRendererEnqueue)(self, s, sb);}
static void pSyncRate(id self, SEL s, float rate, CMTime time)
{
    PLOG(KSync, "sync %p setRate %.2f time %.3f", self, rate, CMTimeGetSeconds(time));
    ((void (*)(id, SEL, float, CMTime))oSyncRate)(self, s, rate, time);
}
static void layerReport(void)
{
    NSArray *all;
    @synchronized ([NSObject class]) {all = gLayers.allObjects;}
    for (id l in all) {
        long status = [l respondsToSelector:@selector(status)] ? (long)[l status] : -9;
        NSError *e = [l respondsToSelector:@selector(error)] ? [l error] : nil;
        BOOL ready = [l respondsToSelector:@selector(isReadyForDisplay)] ? [l isReadyForDisplay] : NO;
        BOOL flush = [l respondsToSelector:@selector(requiresFlushToResumeDecoding)] ? [l requiresFlushToResumeDecoding] : NO;
        CMTimebaseRef tb = [l respondsToSelector:@selector(timebase)] ? (__bridge CMTimebaseRef)[l performSelector:@selector(timebase)] : NULL;
        NSString *frame = [l isKindOfClass:[CALayer class]] ? [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", [(CALayer *)l frame].origin.x, [(CALayer *)l frame].origin.y, [(CALayer *)l frame].size.width, [(CALayer *)l frame].size.height] : @"-";
        PLOG(KLayer, "%{public}s %p status %ld ready %d flush %d tb %.3f rate %.2f hidden %d frame %{public}@ error %{public}@", object_getClassName(l), l, status,
             ready, flush, tb ? CMTimeGetSeconds(CMTimebaseGetTime(tb)) : -1.0, tb ? CMTimebaseGetRate(tb) : -1.0,
             [l isKindOfClass:[CALayer class]] ? [(CALayer *)l isHidden] : -1, frame, e ? e.description : @"-");
    }
}
static void swizzleClass(const char *name, SEL s, IMP n, IMP *o)
{
    Class c = objc_getClass(name);
    if (c) swizzle(c, s, n, o); else os_log(OS_LOG_DEFAULT, "fuxi-gl no class %{public}s", name);
}
static void avProbeStart(void)
{
    swizzleClass("AVSampleBufferDisplayLayer", @selector(enqueueSampleBuffer:), (IMP)pLayerEnqueue, &oLayerEnqueue);
    swizzleClass("AVSampleBufferVideoRenderer", @selector(enqueueSampleBuffer:), (IMP)pRendererEnqueue, &oRendererEnqueue);
    swizzleClass("AVSampleBufferRenderSynchronizer", @selector(setRate:time:), (IMP)pSyncRate, &oSyncRate);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(t, ^{layerReport();});
    dispatch_resume(t);
    static dispatch_source_t keep; keep = t; (void)keep;
}

// ---- round 218: what the Metal device answers for the formats GL renders to, and the textures the app allocates ----
typedef struct {uint64_t w[7];} FuxiPfInfo;
extern FuxiPfInfo MTLPixelFormatGetInfoForDevice(id device, unsigned long format);
static void fuxiDeviceLimits(void);
static void pfDump(void)
{
    fuxiDeviceLimits();   // r273: AppleMetalGLRenderer is loaded by now
    os_log(OS_LOG_DEFAULT, "fuxi-gl pfinfo start");
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    static const unsigned long fmts[] = {10, 30, 70, 71, 80, 81, 90, 110, 115, 125, 252, 253, 255, 260, 261};
    for (unsigned i = 0; i < sizeof fmts / sizeof fmts[0]; ++i) {
        FuxiPfInfo r = MTLPixelFormatGetInfoForDevice(dev, fmts[i]);
        os_log(OS_LOG_DEFAULT, "fuxi-gl pfinfo %{public}s fmt %lu: %016llx %016llx %016llx %016llx %016llx %016llx %016llx",
               [[dev name] UTF8String] ?: "?", fmts[i], r.w[0], r.w[1], r.w[2], r.w[3], r.w[4], r.w[5], r.w[6]);
    }
}
static void probe_glTexImage2D(GLenum target, GLint level, GLint ifmt, GLsizei w, GLsizei h, GLint border, GLenum fmt, GLenum type, const void *px)
{
    glTexImage2D(target, level, ifmt, w, h, border, fmt, type, px);
    GLint name = 0; glGetIntegerv(GL_TEXTURE_BINDING_2D, &name);
    PLOG(KFbStatus, "teximage tex %d lv %d ifmt %#x %dx%d fmt %#x type %#x -> glerr %#x", name, level, ifmt, w, h, fmt, type, glGetError());
}
INTERPOSE(probe_glTexImage2D, glTexImage2D);
static void probe_glTexStorage2D(GLenum target, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h)
{
    glTexStorage2D(target, levels, ifmt, w, h);
    GLint name = 0; glGetIntegerv(GL_TEXTURE_BINDING_2D, &name);
    PLOG(KFbStatus, "texstorage tex %d levels %d ifmt %#x %dx%d -> glerr %#x", name, levels, ifmt, w, h, glGetError());
}
INTERPOSE(probe_glTexStorage2D, glTexStorage2D);

__attribute__((constructor)) static void fuxiGLProbeStart(void)
{
    Class c = objc_getClass("EAGLContext");
    os_log(OS_LOG_DEFAULT, "fuxi-gl probe loaded in %{public}s EAGLContext %p", getprogname(), c);
    // AVFoundation is loaded later than this library by some apps: the classes are looked up once the main queue runs.
    dispatch_async(dispatch_get_main_queue(), ^{avProbeStart();});
    if (!c) return;
    swizzle(c, @selector(initWithAPI:), (IMP)pInitApi, &oInitApi);
    swizzle(c, @selector(initWithAPI:sharegroup:), (IMP)pInitShare, &oInitShare);
    swizzle(c, @selector(renderbufferStorage:fromDrawable:), (IMP)pStorage, &oStorage);
    swizzle(c, @selector(presentRenderbuffer:), (IMP)pPresent, &oPresent);
    Method m = class_getClassMethod(c, @selector(setCurrentContext:));
    if (m) oSetCurrent = method_setImplementation(m, (IMP)pSetCurrent);
}

// r269: which call raises the GL_INVALID_ENUM (0x500) seen before each video frame's luma texture. Each wrapper checks the error after
// the call and logs only a non-zero one (first 60 overall), so a quiet frame logs nothing.
static _Atomic unsigned gErrLogged;
#define GLERR_CHECK(fmt, ...) do {GLenum e_ = glGetError(); if (e_ && atomic_fetch_add(&gErrLogged, 1) < 60) \
    os_log(OS_LOG_DEFAULT, "fuxi-gl glerr %#x after " fmt, e_, ##__VA_ARGS__);} while (0)
static void p_glTexParameteri(GLenum t, GLenum p, GLint v) {glTexParameteri(t, p, v); GLERR_CHECK("glTexParameteri %#x %#x %#x", t, p, v);}
INTERPOSE(p_glTexParameteri, glTexParameteri);
static void p_glTexParameterf(GLenum t, GLenum p, GLfloat v) {glTexParameterf(t, p, v); GLERR_CHECK("glTexParameterf %#x %#x %f", t, p, v);}
INTERPOSE(p_glTexParameterf, glTexParameterf);
static void p_glBindTexture(GLenum t, GLuint n) {glBindTexture(t, n); GLERR_CHECK("glBindTexture %#x %u", t, n);}
INTERPOSE(p_glBindTexture, glBindTexture);
static void p_glActiveTexture(GLenum u) {glActiveTexture(u); GLERR_CHECK("glActiveTexture %#x", u);}
INTERPOSE(p_glActiveTexture, glActiveTexture);
static void p_glEnable(GLenum c) {glEnable(c); GLERR_CHECK("glEnable %#x", c);}
INTERPOSE(p_glEnable, glEnable);
static void p_glDisable(GLenum c) {glDisable(c); GLERR_CHECK("glDisable %#x", c);}
INTERPOSE(p_glDisable, glDisable);
static void p_glPixelStorei(GLenum p, GLint v) {glPixelStorei(p, v); GLERR_CHECK("glPixelStorei %#x %d", p, v);}
INTERPOSE(p_glPixelStorei, glPixelStorei);
static void p_glGetIntegerv(GLenum p, GLint *v) {glGetIntegerv(p, v); GLERR_CHECK("glGetIntegerv %#x", p);}
INTERPOSE(p_glGetIntegerv, glGetIntegerv);
static void fuxiDrawTarget(const char *what, GLsizei c);
static void p_glDrawArrays(GLenum m, GLint f, GLsizei c) {fuxiDrawTarget("arrays", c); glDrawArrays(m, f, c); GLERR_CHECK("glDrawArrays %#x %d %d", m, f, c);}
INTERPOSE(p_glDrawArrays, glDrawArrays);
// r270: the target of the first draws: bound framebuffer, its colour attachment, its status, the bound texture of units 0..2
static _Atomic unsigned gDrawLogged;
static void fuxiDrawTarget(const char *what, GLsizei c)
{
    if (atomic_fetch_add(&gDrawLogged, 1) >= 120) return;
    GLint fbo = 0, att = 0, attType = 0, unit = 0, t0 = 0, t1 = 0, t2 = 0, prog = 0, vp[4] = {0};
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
    if (fbo) {
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attType);
        if (attType) glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &att);
    }
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
    glActiveTexture(GL_TEXTURE0); glGetIntegerv(GL_TEXTURE_BINDING_2D, &t0);
    glActiveTexture(GL_TEXTURE1); glGetIntegerv(GL_TEXTURE_BINDING_2D, &t1);
    glActiveTexture(GL_TEXTURE2); glGetIntegerv(GL_TEXTURE_BINDING_2D, &t2);
    glActiveTexture(unit);
    glGetIntegerv(GL_CURRENT_PROGRAM, &prog); glGetIntegerv(GL_VIEWPORT, vp);
    GLenum e = glGetError();
    os_log(OS_LOG_DEFAULT, "fuxi-gl draw %{public}s %d ctx %p fbo %d att %#x/%d status %#x tex %d %d %d prog %d vp %dx%d err %#x", what, c,
           (__bridge void *)[EAGLContext currentContext], fbo, attType, att, st, t0, t1, t2, prog, vp[2], vp[3], e);
}
static void p_glDrawElements(GLenum m, GLsizei c, GLenum t, const void *i) {fuxiDrawTarget("elements", c); glDrawElements(m, c, t, i); GLERR_CHECK("glDrawElements %#x %d %#x", m, c, t);}
INTERPOSE(p_glDrawElements, glDrawElements);
static void p_glUseProgram(GLuint p) {glUseProgram(p); GLERR_CHECK("glUseProgram %u", p);}
INTERPOSE(p_glUseProgram, glUseProgram);
static void p_glBindFramebuffer(GLenum t, GLuint f) {glBindFramebuffer(t, f); GLERR_CHECK("glBindFramebuffer %#x %u", t, f);}
INTERPOSE(p_glBindFramebuffer, glBindFramebuffer);
static void p_glFramebufferTexture2D(GLenum t, GLenum a, GLenum tt, GLuint n, GLint l) {glFramebufferTexture2D(t, a, tt, n, l); GLERR_CHECK("glFramebufferTexture2D %#x %#x %#x %u %d", t, a, tt, n, l);}
INTERPOSE(p_glFramebufferTexture2D, glFramebufferTexture2D);
static void p_glViewport(GLint x, GLint y, GLsizei w, GLsizei h) {glViewport(x, y, w, h); GLERR_CHECK("glViewport %d %d %d %d", x, y, w, h);}
INTERPOSE(p_glViewport, glViewport);
static void p_glClear(GLbitfield m) {glClear(m); GLERR_CHECK("glClear %#x", m);}
INTERPOSE(p_glClear, glClear);
static void p_glFlush(void) {glFlush(); GLERR_CHECK("glFlush");}
INTERPOSE(p_glFlush, glFlush);
static void p_glFinish(void) {glFinish(); GLERR_CHECK("glFinish");}
INTERPOSE(p_glFinish, glFinish);
static void p_glUniform1i(GLint l, GLint v) {glUniform1i(l, v); GLERR_CHECK("glUniform1i %d %d", l, v);}
INTERPOSE(p_glUniform1i, glUniform1i);
static void p_glVertexAttribPointer(GLuint i, GLint s, GLenum t, GLboolean n, GLsizei st, const void *p) {glVertexAttribPointer(i, s, t, n, st, p); GLERR_CHECK("glVertexAttribPointer %u %d %#x", i, s, t);}
INTERPOSE(p_glVertexAttribPointer, glVertexAttribPointer);
static void p_glEnableVertexAttribArray(GLuint i) {glEnableVertexAttribArray(i); GLERR_CHECK("glEnableVertexAttribArray %u", i);}
INTERPOSE(p_glEnableVertexAttribArray, glEnableVertexAttribArray);
static void p_glUniformMatrix4fv(GLint l, GLsizei c, GLboolean t, const GLfloat *v) {glUniformMatrix4fv(l, c, t, v); GLERR_CHECK("glUniformMatrix4fv %d", l);}
INTERPOSE(p_glUniformMatrix4fv, glUniformMatrix4fv);
static void p_glUniformMatrix3fv(GLint l, GLsizei c, GLboolean t, const GLfloat *v) {glUniformMatrix3fv(l, c, t, v); GLERR_CHECK("glUniformMatrix3fv %d", l);}
INTERPOSE(p_glUniformMatrix3fv, glUniformMatrix3fv);
static void p_glBlendFunc(GLenum s, GLenum d) {glBlendFunc(s, d); GLERR_CHECK("glBlendFunc %#x %#x", s, d);}
INTERPOSE(p_glBlendFunc, glBlendFunc);
static void p_glHint(GLenum t, GLenum m) {glHint(t, m); GLERR_CHECK("glHint %#x %#x", t, m);}
INTERPOSE(p_glHint, glHint);

// r270: how the frames reach the screen: CALayer contents set to an IOSurface / CVPixelBuffer / CGImage (first 60, class and size)
static _Atomic unsigned gContentsLogged;
static void (*gOrigSetContents)(id, SEL, id);
static void fuxi_setContents(id self, SEL _cmd, id contents)
{
    gOrigSetContents(self, _cmd, contents);
    if (!contents) return;
    CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)contents);
    const bool surf = tid == IOSurfaceGetTypeID(), pb = tid == CVPixelBufferGetTypeID();
    if (!surf && !pb) return;
    if (atomic_fetch_add(&gContentsLogged, 1) >= 60) return;
    IOSurfaceRef s = surf ? (__bridge IOSurfaceRef)contents : CVPixelBufferGetIOSurface((__bridge CVPixelBufferRef)contents);
    CALayer *l = self;
    os_log(OS_LOG_DEFAULT, "fuxi-gl contents %{public}s %p <- %{public}s surf %u fmt %08x %zux%zu hidden %d opacity %.2f frame %.0f,%.0f %.0fx%.0f",
           object_getClassName(self), self, surf ? "IOSurface" : "CVPixelBuffer", s ? IOSurfaceGetID(s) : 0, s ? IOSurfaceGetPixelFormat(s) : 0,
           s ? IOSurfaceGetWidth(s) : 0, s ? IOSurfaceGetHeight(s) : 0, l.hidden, l.opacity, l.frame.origin.x, l.frame.origin.y, l.frame.size.width, l.frame.size.height);
}
__attribute__((constructor)) static void fuxiHookContents(void)
{
    Method m = class_getInstanceMethod([CALayer class], @selector(setContents:));
    if (m) gOrigSetContents = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)fuxi_setContents);
}

// r272: AppleMetalGLRenderer's GLDFramebufferRec::updateState refuses every framebuffer (0x8cdd) when the device's answer to one
// count is below the attachments' bits per sample. Name the device's framebuffer/bits/render-target methods and their answers.
#import <Metal/Metal.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
// r273: the two calls GLDFramebufferRec::updateState makes (unslid 0x2480b1b60 with the pixel format, 0x2480755d0 for the limit): decode
// each stub (adrp/ldr/add) and name the selector it loads into x1, or the function its branch reaches.
static void fuxiStubs(void)
{
    intptr_t slide = 0; bool found = false;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *n = _dyld_get_image_name(i);
        if (n && strstr(n, "AppleMetalGLRenderer")) {slide = _dyld_get_image_vmaddr_slide(i); found = true; break;}
    }
    os_log(OS_LOG_DEFAULT, "fuxi-gl stubs renderer %d slide %#lx", found, (long)slide);
    if (!found) return;
    static const uint64_t stubs[] = {0x2480755d0ull, 0x2480b1b60ull};
    for (unsigned s = 0; s < 2; ++s) {
        const uint32_t *ins = (const uint32_t *)(uintptr_t)(stubs[s] + (uint64_t)slide);
        uint64_t reg[32] = {0}; const char *selname = NULL; uint64_t target = 0;
        for (unsigned k = 0; k < 8; ++k) {
            const uint32_t w = ins[k]; const unsigned rd = w & 31, rn = (w >> 5) & 31;
            const uint64_t pc = (uint64_t)(uintptr_t)&ins[k];
            if ((w & 0x9f000000u) == 0x90000000u) {   // adrp
                int64_t imm = ((int64_t)(((w >> 5) & 0x7ffff) << 2 | ((w >> 29) & 3))) << 12;
                if (imm & (1ll << 32)) imm |= ~((1ll << 33) - 1);
                reg[rd] = (pc & ~0xfffull) + (uint64_t)imm;
            } else if ((w & 0xffc00000u) == 0xf9400000u) {   // ldr x, [x, #imm]
                reg[rd] = *(const uint64_t *)(uintptr_t)(reg[rn] + (((w >> 10) & 0xfff) << 3));
                if (rd == 1) selname = sel_getName((SEL)(uintptr_t)reg[1]);
                if (rd == 16 || rd == 17) target = reg[rd];
            } else if ((w & 0xff800000u) == 0x91000000u) {   // add x, x, #imm
                reg[rd] = reg[rn] + ((w >> 10) & 0xfff);
            } else if ((w & 0xfc000000u) == 0x14000000u || (w & 0xfc000000u) == 0x94000000u) {   // b / bl
                int64_t imm = (int64_t)(w & 0x3ffffff) << 2; if (imm & (1ll << 27)) imm |= ~((1ll << 28) - 1);
                target = pc + (uint64_t)imm; break;
            } else if ((w & 0xfffffc1fu) == 0xd61f0000u || (w & 0xfffff800u) == 0xd71f0800u) {   // br / braa
                target = target ? target : reg[rn]; break;
            }
        }
        Dl_info di = {0}; const char *tname = (target && dladdr((const void *)(uintptr_t)target, &di)) ? di.dli_sname : NULL;
        os_log(OS_LOG_DEFAULT, "fuxi-gl stubs %#llx: %08x %08x %08x %08x %08x %08x sel %{public}s target %#llx %{public}s", stubs[s],
               ins[0], ins[1], ins[2], ins[3], ins[4], ins[5], selname ?: "-", target, tname ?: "-");
    }
}
static void fuxiDeviceLimits(void)
{
    fuxiStubs();
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    os_log(OS_LOG_DEFAULT, "fuxi-gl devlimits device %{public}s", dev ? object_getClassName(dev) : "nil");
    if (!dev) {os_log(OS_LOG_DEFAULT, "fuxi-gl devlimits no device"); return;}
    for (Class c = object_getClass(dev); c; c = class_getSuperclass(c)) {
        unsigned n = 0; Method *ms = class_copyMethodList(c, &n);
        for (unsigned i = 0; i < n; ++i) {
            const char *name = sel_getName(method_getName(ms[i]));
            if (!strcasestr(name, "framebuffer") && !strcasestr(name, "bits") && !strcasestr(name, "rendertarget") && !strcasestr(name, "colorattach")) continue;
            const char *types = method_getTypeEncoding(ms[i]);
            if (method_getNumberOfArguments(ms[i]) == 2 && types && (types[0] == 'Q' || types[0] == 'I' || types[0] == 'q' || types[0] == 'B' || types[0] == 'C')) {
                unsigned long long v = ((unsigned long long (*)(id, SEL))objc_msgSend)(dev, method_getName(ms[i]));
                if (types[0] == 'B' || types[0] == 'C') v &= 0xff; else if (types[0] == 'I') v &= 0xffffffffull;
                os_log(OS_LOG_DEFAULT, "fuxi-gl devlimits %{public}s %{public}s %{public}s = %llu", class_getName(c), name, types, v);
            } else {
                os_log(OS_LOG_DEFAULT, "fuxi-gl devlimits %{public}s %{public}s %{public}s (args %u)", class_getName(c), name, types ?: "?", method_getNumberOfArguments(ms[i]));
            }
        }
        free(ms);
    }
}
__attribute__((constructor)) static void fuxiDeviceLimitsLater(void)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{fuxiDeviceLimits();});
}
