// SPDX-License-Identifier: BSD-2-Clause-Patent
// Registers and publishes AppleCamera (FuxiCameraService.cpp) for iOS 27 cameracaptured / CMCapture.
// Enabled by default (camera=1); pass camera=0 in boot-args to disable.
#include <IOKit/IOService.h>
#include <libkern/OSKextLib.h>
#include <mach/kmod.h>
#include <pexpert/pexpert.h>

extern kmod_info_t g_kernel_kmod_info;
extern "C" void fuxi_camera_service_static_init(void) __asm__("__GLOBAL__sub_I_FuxiCameraService.cpp");
extern "C" void fuxi_camera_service_start(void);
extern "C" { extern volatile int32_t native_camera_service[4]; }

extern "C" void fuxi_camera_probe(void) {
    unsigned enabled = 1;
    PE_parse_boot_argn("camera", &enabled, sizeof(enabled));
    if (enabled == 0 || native_camera_service[0] != 0) return;
    void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if (!handle) {
        native_camera_service[0] = -8;
        native_camera_service[1] = -12;
        printf("[fuxi-camera] preModLoad failed\n");
        return;
    }
    fuxi_camera_service_static_init();
    const OSReturn status = OSMetaClass::postModLoad(handle);
    if (status) {
        native_camera_service[0] = -9;
        native_camera_service[1] = status;
        printf("[fuxi-camera] postModLoad 0x%x\n", status);
        return;
    }
    fuxi_camera_service_start();
}
