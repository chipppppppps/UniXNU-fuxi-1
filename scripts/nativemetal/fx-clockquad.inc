// fuxi r413: the globe of Weather (NanoUniverse, drawn in ClockKitUI's CLKUIMetalQuadView) asks its layer for a 10-bit extended range format
// when its colour space is P3. The driver has no such render target, so CAMetalLayer threw "unsupported extended range format" and Weather
// ended. Colour space 0 is the view's own standard choice, BGRA8 sRGB: same transfer curve, standard gamut.
#include <objc/runtime.h>
static id (*fuxiOriginalQuadInit)(id, SEL, CGRect, id, unsigned long, long, id);
static id fuxiQuadInit(id self, SEL command, CGRect frame, id identifier, unsigned long options, long space, id queue) {
    return fuxiOriginalQuadInit(self, command, frame, identifier, options, (space == 2 || space == 3) ? 0 : space, queue);
}
// Runs once, when the driver loads into Weather. ClockKitUI is linked at launch (WeatherUI, ClockKit), so the class is there already. Do not
// move this into an objc_addLoadImageFunc callback: that runs with the runtime lock held, and a class lookup there ends the process (r413).
__attribute__((constructor)) static void fuxi_nm_clockquad(void) {
    const char *pn = getprogname();
    if (!pn || strncmp(pn, "Weather", 7)) return;
    Class c = objc_lookUpClass("CLKUIMetalQuadView");
    if (!c) { os_log_error(OS_LOG_DEFAULT, "fuxi-web clockquad: class not loaded; inactive"); return; }
    Method m = class_getInstanceMethod(c, sel_registerName("initWithFrame:identifier:options:colorSpace:asyncRenderQueue:"));
    char type[16] = "";
    if (m) method_getArgumentType(m, 5, type, sizeof type);
    if (!m || method_getNumberOfArguments(m) != 7 || (type[0] != 'q' && type[0] != 'Q')) {
        os_log_error(OS_LOG_DEFAULT, "fuxi-web clockquad: ABI mismatch (%{public}s); inactive", type);
        return;
    }
    fuxiOriginalQuadInit = (id (*)(id, SEL, CGRect, id, unsigned long, long, id))method_getImplementation(m);
    method_setImplementation(m, (IMP)fuxiQuadInit);
    os_log_error(OS_LOG_DEFAULT, "fuxi-web clockquad: active");
}
