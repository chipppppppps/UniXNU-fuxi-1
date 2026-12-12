// SPDX-License-Identifier: BSD-2-Clause-Patent
// Publishes the native IOKit "AppleCamera" service matched by iOS 27 CMCapture.framework
// (ProbeCameraDriverService table entry 0: "AppleCamera" -> "/System/Library/MediaCapture/ISP.mediacapture"
// -> "ISPCaptureDeviceCreate"). Phase 1 registers the service with zero camera hardware touches so
// cameracaptured loads our native ISP.mediacapture HAL plugin cleanly; Phase 2 will attach a
// FuxiCameraUserClient backed by SM8550 CCI/CSIPHY/IFE front-camera capture.
#include <IOKit/IOService.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>

extern "C" {
// [0] state (1 published; negative on failure), [1] postModLoad status, [2..3] reserved
volatile int32_t native_camera_service[4];
}

class AppleCamera : public IOService {
    OSDeclareDefaultStructors(AppleCamera)
public:
    bool startCamera() {
        setProperty("NativeSandboxGrantProcess", "cameracaptured,mediaserverd");
        setProperty("FuxiCameraPhase", "1-mock");
        /* Publish IODeviceTree:/arm-io/isp (camera-front=1, camera-rear=1) matching real V57AP
         * DeviceTree so MobileGestalt reports Front/Rear/Still camera capabilities and SpringBoard
         * exposes Camera.app on the Home Screen. */
        if (IORegistryEntry *armIo = IORegistryEntry::fromPath("/arm-io", gIODTPlane)) {
            const uint32_t one = 1;
            setProperty("camera-front", (void *)&one, sizeof(one));
            setProperty("camera-rear", (void *)&one, sizeof(one));
            setProperty("device_type", (void *)"isp", 4);
            setName("isp", gIODTPlane);
            attachToParent(armIo, gIODTPlane);
            armIo->release();
        }
        registerService();
        return true;
    }
};
OSDefineMetaClassAndStructors(AppleCamera, IOService)

extern "C" void fuxi_camera_service_start(void) {
    AppleCamera *cam = OSTypeAlloc(AppleCamera);
    if (!cam || !cam->init() || !cam->attach(IOService::getPlatform())) {
        if (cam) cam->release();
        native_camera_service[0] = -1;
        IOLog("[fuxi-camera] AppleCamera attach failed\n");
        return;
    }
    if (!cam->start(IOService::getPlatform()) || !cam->startCamera()) {
        native_camera_service[0] = -2;
        cam->detach(IOService::getPlatform());
        cam->release();
        IOLog("[fuxi-camera] AppleCamera start failed\n");
        return;
    }
    native_camera_service[0] = 1;
    IOLog("[fuxi-camera] AppleCamera service published\n");
}
