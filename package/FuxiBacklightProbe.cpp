// SPDX-License-Identifier: BSD-2-Clause-Patent
// Starts the fuxi panel brightness service (FuxiBacklight.cpp) with boot argument backlight=1, as UniXNU-sheng BacklightProbe.cpp does:
// registers that file's classes with the kernel's module (its static initializer, which the build takes out of __mod_init_func), then
// checks the DSI host and publishes the service.
#include <IOKit/IOService.h>
#include <libkern/OSKextLib.h>
#include <mach/kmod.h>
#include <pexpert/pexpert.h>

extern kmod_info_t g_kernel_kmod_info;
extern "C" void native_backlight_static_init(void) __asm__("__GLOBAL__sub_I_FuxiBacklight.cpp");
extern "C" void fuxi_backlight_start(void);
extern "C" {extern volatile int32_t native_backlight_stats[16];}

extern "C" void fuxi_backlight_probe(void) {
    unsigned enabled = 0;
    const bool asked = PE_parse_boot_argn("backlight", &enabled, sizeof enabled);
    printf("[fuxi-backlight] probe: backlight=%u%s stage=%d\n", enabled, asked ? "" : " (not set)", native_backlight_stats[0]);
    if (!asked || enabled != 1 || native_backlight_stats[0]) return;
    void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if (!handle) {native_backlight_stats[9] = -12; native_backlight_stats[0] = -8; printf("[fuxi-backlight] preModLoad failed\n"); return;}
    native_backlight_static_init();
    const OSReturn status = OSMetaClass::postModLoad(handle);
    if (status) {native_backlight_stats[9] = status; native_backlight_stats[0] = -8; printf("[fuxi-backlight] postModLoad 0x%x\n", status); return;}
    fuxi_backlight_start();
}
