// SPDX-License-Identifier: BSD-2-Clause-Patent
// Publishes the native IOKit "AppleCamera" service matched by iOS 27 CMCapture.framework
// (ProbeCameraDriverService table entry 0: "AppleCamera" -> "/System/Library/MediaCapture/ISP.mediacapture"
// -> "ISPCaptureDeviceCreate"). Phase 1 registers the service with zero camera hardware touches so
// cameracaptured loads our native ISP.mediacapture HAL plugin cleanly; Phase 2 will attach a
// FuxiCameraUserClient backed by SM8550 CCI/CSIPHY/IFE front-camera capture.
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>

extern "C" {
// [0] state (1 published; negative on failure), [1] postModLoad status, [2..3] reserved
volatile int32_t native_camera_service[4];
IOBufferMemoryDescriptor *fuxi_cam_get_dma_buf(void);
int fuxi_cam_stream_start(uint32_t sensorId, uint32_t modeId, uint32_t *outW, uint32_t *outH, uint32_t *outStride);
int fuxi_cam_stream_stop(void);
}

class FuxiCameraUserClient : public IOUserClient {
    OSDeclareDefaultStructors(FuxiCameraUserClient)
public:
    bool initWithTask(task_t task, void *security, UInt32 type, OSDictionary *properties) override {
        return IOUserClient::initWithTask(task, security, type, properties);
    }
    bool start(IOService *provider) override {
        if (!IOUserClient::start(provider)) return false;
        IOLog("[fuxi-camera] FuxiCameraUserClient opened\n");
        return true;
    }
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args,
                            IOExternalMethodDispatch *, OSObject *, void *) override {
        if (selector == 0) {
            uint32_t sensorId = (args && args->scalarInputCount >= 1) ? (uint32_t)args->scalarInput[0] : 0;
            uint32_t modeId = (args && args->scalarInputCount >= 2) ? (uint32_t)args->scalarInput[1] : 0;
            uint32_t w = 0, h = 0, stride = 0;
            if (fuxi_cam_stream_start(sensorId, modeId, &w, &h, &stride) != 0) return kIOReturnError;
            if (args && args->scalarOutput && args->scalarOutputCount >= 3) {
                args->scalarOutput[0] = w;
                args->scalarOutput[1] = h;
                args->scalarOutput[2] = stride;
                args->scalarOutputCount = 3;
            }
            return kIOReturnSuccess;
        }
        if (selector == 1) {
            fuxi_cam_stream_stop();
            return kIOReturnSuccess;
        }
        return kIOReturnBadArgument;
    }
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override {
        if (type != 0 || !memory) return kIOReturnBadArgument;
        IOBufferMemoryDescriptor *buf = fuxi_cam_get_dma_buf();
        if (!buf) return kIOReturnNotReady;
        buf->retain();
        *memory = buf;
        if (options) *options = kIOMapInhibitCache;
        return kIOReturnSuccess;
    }
    IOReturn clientClose(void) override {
        fuxi_cam_stream_stop();
        terminate();
        return kIOReturnSuccess;
    }
};
OSDefineMetaClassAndStructors(FuxiCameraUserClient, IOUserClient)

class AppleCamera : public IOService {
    OSDeclareDefaultStructors(AppleCamera)
public:
    bool startCamera() {
        setProperty("NativeSandboxGrantProcess", "*");
        setProperty("IOUserClientClass", "FuxiCameraUserClient");
        setProperty("FuxiCameraPhase", "2-live-dma");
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
