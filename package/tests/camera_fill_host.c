// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host ASan+UBSan unit test for Fuxi Camera Phase 1 pixel fill helpers and iOS 27 CMBase/FigCapture vtable offsets.
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "FuxiCameraFill.h"

/* Mirror the exact C vtable struct layouts from camera/FuxiIspCapture.m and assert their byte offsets
 * match the zword-verified iOS 27.0.1 (24A446) CoreMedia & CMCapture ABI. */
typedef struct {
    uint64_t version;
    size_t derivedStorageSize;
    void *reserved;
    void (*invalidate)(void *);
    void (*finalize)(void *);
    void *(*copyDebugDescription)(void *);
    int32_t (*copyProperty)(void *, void *, void *, void *);
    int32_t (*setProperty)(void *, void *, void *);
} TestCMBaseClass;

typedef struct {
    uint64_t version;
    int32_t (*copySyncGroup)(void *, void *, void *);
    int32_t (*requestControl)(void *, void *, void *);
    int32_t (*relinquishControl)(void *, void *, void *);
} TestDeviceClass;

typedef struct {
    uint64_t version;
    const TestCMBaseClass *baseClass;
    const TestDeviceClass *device;
} TestDeviceVTable;

typedef struct {
    uint64_t version;
    int32_t (*start)(void *);
    int32_t (*stop)(void *);
    int32_t (*addAttachments)(void *, void *);
    int32_t (*v3Noop)(void *);
} TestStreamClass;

typedef struct {
    uint64_t version;
    const TestCMBaseClass *baseClass;
    const TestStreamClass *stream;
} TestStreamVTable;

static void test_abi_offsets(void) {
    assert(offsetof(TestCMBaseClass, version) == 0x00);
    assert(offsetof(TestCMBaseClass, derivedStorageSize) == 0x08);
    assert(offsetof(TestCMBaseClass, invalidate) == 0x18);
    assert(offsetof(TestCMBaseClass, finalize) == 0x20);
    assert(offsetof(TestCMBaseClass, copyDebugDescription) == 0x28);
    assert(offsetof(TestCMBaseClass, copyProperty) == 0x30);
    assert(offsetof(TestCMBaseClass, setProperty) == 0x38);

    assert(offsetof(TestDeviceClass, version) == 0x00);
    assert(offsetof(TestDeviceClass, copySyncGroup) == 0x08);
    assert(offsetof(TestDeviceClass, requestControl) == 0x10);
    assert(offsetof(TestDeviceClass, relinquishControl) == 0x18);
    assert(offsetof(TestDeviceVTable, baseClass) == 0x08);
    assert(offsetof(TestDeviceVTable, device) == 0x10);

    assert(offsetof(TestStreamClass, version) == 0x00);
    assert(offsetof(TestStreamClass, start) == 0x08);
    assert(offsetof(TestStreamClass, stop) == 0x10);
    assert(offsetof(TestStreamClass, addAttachments) == 0x18);
    assert(offsetof(TestStreamClass, v3Noop) == 0x20);
    assert(offsetof(TestStreamVTable, baseClass) == 0x08);
    assert(offsetof(TestStreamVTable, stream) == 0x10);
}

static void test_nv12_fill(uint32_t pixfmt, int is_front, uint8_t expect_y) {
    const uint32_t w = 64, h = 48;
    const size_t y_stride = 80;  /* padded > w */
    const size_t uv_stride = 80;
    uint8_t *y = calloc(h, y_stride);
    uint8_t *uv = calloc(h / 2, uv_stride);
    assert(y && uv);
    memset(y, 0x5A, h * y_stride);
    memset(uv, 0x5A, (h / 2) * uv_stride);

    fuxi_camera_fill_nv12(y, y_stride, uv, uv_stride, w, h, pixfmt, is_front);
    for (uint32_t r = 0; r < h; ++r) {
        for (uint32_t c = 0; c < w; ++c) {
            assert(y[r * y_stride + c] == expect_y);
        }
        for (uint32_t c = w; c < y_stride; ++c) {
            assert(y[r * y_stride + c] == 0x5A); /* padding untouched */
        }
    }
    for (uint32_t r = 0; r < h / 2; ++r) {
        for (uint32_t c = 0; c < w; ++c) {
            assert(uv[r * uv_stride + c] == 128u);
        }
        for (uint32_t c = w; c < uv_stride; ++c) {
            assert(uv[r * uv_stride + c] == 0x5A);
        }
    }
    free(y);
    free(uv);
}

static void test_bgra_fill(int is_front, uint32_t expect_px) {
    const uint32_t w = 32, h = 16;
    const size_t stride = 160; /* 40 px > 32 px */
    uint8_t *buf = calloc(h, stride);
    assert(buf);
    memset(buf, 0x33, h * stride);
    fuxi_camera_fill_bgra(buf, stride, w, h, is_front);
    for (uint32_t r = 0; r < h; ++r) {
        const uint32_t *row = (const uint32_t *)(buf + r * stride);
        for (uint32_t c = 0; c < w; ++c) {
            assert(row[c] == expect_px);
        }
        for (uint32_t c = w * 4; c < stride; ++c) {
            assert(buf[r * stride + c] == 0x33);
        }
    }
    free(buf);
}

static void test_nv12_10bit_fill(uint32_t pixfmt, int is_front, uint16_t expect_y) {
    const uint32_t w = 32, h = 24;
    const uint32_t uv_h = (pixfmt == FUXI_PIXFMT_X422) ? h : (h / 2);
    const size_t y_stride = 80;  /* 40 uint16 > 32 */
    const size_t uv_stride = 80;
    uint8_t *y = calloc(h, y_stride);
    uint8_t *uv = calloc(uv_h, uv_stride);
    assert(y && uv);
    memset(y, 0x5A, h * y_stride);
    memset(uv, 0x5A, uv_h * uv_stride);

    assert(fuxi_camera_is_10bit_biplanar(pixfmt) == 1);
    fuxi_camera_fill_nv12_10bit(y, y_stride, uv, uv_stride, w, h, pixfmt, is_front);
    for (uint32_t r = 0; r < h; ++r) {
        const uint16_t *row = (const uint16_t *)(y + r * y_stride);
        for (uint32_t c = 0; c < w; ++c) {
            assert(row[c] == expect_y);
        }
        for (size_t b = (size_t)w * 2u; b < y_stride; ++b) {
            assert(y[r * y_stride + b] == 0x5A);
        }
    }
    for (uint32_t r = 0; r < uv_h; ++r) {
        const uint16_t *row = (const uint16_t *)(uv + r * uv_stride);
        for (uint32_t c = 0; c < w; ++c) {
            assert(row[c] == 0x8000u);
        }
        for (size_t b = (size_t)w * 2u; b < uv_stride; ++b) {
            assert(uv[r * uv_stride + b] == 0x5A);
        }
    }
    free(y);
    free(uv);
}

int main(void) {
    test_abi_offsets();
    test_nv12_fill(FUXI_PIXFMT_420F, 1, 255u);
    test_nv12_fill(FUXI_PIXFMT_420F, 0, 0u);
    test_nv12_fill(FUXI_PIXFMT_420V, 1, 235u);
    test_nv12_fill(FUXI_PIXFMT_420V, 0, 16u);
    test_nv12_10bit_fill(FUXI_PIXFMT_X420, 1, 0xEB00u);
    test_nv12_10bit_fill(FUXI_PIXFMT_X420, 0, 0x1000u);
    test_nv12_10bit_fill(FUXI_PIXFMT_XF20, 1, 0xFFC0u);
    test_nv12_10bit_fill(FUXI_PIXFMT_XF20, 0, 0x0000u);
    test_nv12_10bit_fill(FUXI_PIXFMT_X422, 1, 0xEB00u);
    test_nv12_10bit_fill(FUXI_PIXFMT_X422, 0, 0x1000u);
    test_bgra_fill(1, 0xFFFFFFFFu);
    test_bgra_fill(0, 0xFF000000u);
    printf("PASS: camera_fill_host (NV12/422 8/10-bit 420f/420v/x420/xf20/x422 + BGRA + 24A446 vtable offsets)\n");
    return 0;
}
