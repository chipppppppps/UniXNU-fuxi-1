// SPDX-License-Identifier: BSD-2-Clause-Patent
// Solid-color pixel buffer fill helpers for Fuxi Phase 1 mock camera HAL:
//   - Front camera (PortTypeFront): pure white (unmistakable live preview)
//   - Rear camera  (PortTypeBack):  pure black
// Kept pure C so host ASan+UBSan tests (package/tests/camera_fill_host.c) can verify every pixel format.
#ifndef FUXI_CAMERA_FILL_H
#define FUXI_CAMERA_FILL_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum {
    FUXI_PIXFMT_420F = 0x34323066u, /* '420f' kCVPixelFormatType_420YpCbCr8BiPlanarFullRange */
    FUXI_PIXFMT_420V = 0x34323076u, /* '420v' kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange */
    FUXI_PIXFMT_X420 = 0x78343230u, /* 'x420' kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange */
    FUXI_PIXFMT_XF20 = 0x78663230u, /* 'xf20' kCVPixelFormatType_420YpCbCr10BiPlanarFullRange */
    FUXI_PIXFMT_X422 = 0x78343232u, /* 'x422' kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange */
    FUXI_PIXFMT_L008 = 0x4c303038u, /* 'L008' kCVPixelFormatType_OneComponent8 */
    FUXI_PIXFMT_L016 = 0x4c303136u, /* 'L016' kCVPixelFormatType_OneComponent16 */
    FUXI_PIXFMT_JSPP = 0x6a737070u, /* 'jspp' packed JPEG/still metadata format */
    FUXI_PIXFMT_BGRA = 0x42475241u, /* 'BGRA' kCVPixelFormatType_32BGRA */
    FUXI_PIXFMT_HDEP = 0x68646570u, /* 'hdep' kCVPixelFormatType_DepthFloat16 */
    FUXI_PIXFMT_FDEP = 0x66646570u, /* 'fdep' kCVPixelFormatType_DepthFloat32 */
    FUXI_PIXFMT_HDIS = 0x68646973u, /* 'hdis' kCVPixelFormatType_DisparityFloat16 */
    FUXI_PIXFMT_FDIS = 0x66646973u, /* 'fdis' kCVPixelFormatType_DisparityFloat32 */
    FUXI_PIXFMT_BGG4 = 0x62676734u, /* 'bgg4' kCVPixelFormatType_14Bayer_BGGR */
    FUXI_PIXFMT_RGG4 = 0x72676734u, /* 'rgg4' kCVPixelFormatType_14Bayer_RGGB */
    FUXI_PIXFMT_GRB4 = 0x67726234u, /* 'grb4' kCVPixelFormatType_14Bayer_GRBG */
    FUXI_PIXFMT_GBR4 = 0x67627234u, /* 'gbr4' kCVPixelFormatType_14Bayer_GBRG */
    FUXI_PIXFMT_BP10 = 0x62703130u, /* 'bp10' 10-bit packed Bayer */
    FUXI_PIXFMT_BP12 = 0x62703132u, /* 'bp12' 12-bit packed Bayer */
    FUXI_PIXFMT_BP14 = 0x62703134u, /* 'bp14' 14-bit packed Bayer */
    FUXI_PIXFMT_RGGB = 0x72676762u, /* 'rggb' Bayer RGGB */
    FUXI_PIXFMT_BXC8 = 0x62786338u, /* 'bxc8' kCVPixelFormatType_VersatileSenselArray10CompandedIn8 */
};

static inline int fuxi_camera_is_10bit_biplanar(uint32_t pixfmt) {
    return (pixfmt == FUXI_PIXFMT_X420 || pixfmt == FUXI_PIXFMT_XF20 || pixfmt == FUXI_PIXFMT_X422);
}

static inline uint16_t fuxi_camera_luma10_for_role(uint32_t pixfmt, int is_front) {
    if (pixfmt == FUXI_PIXFMT_X420 || pixfmt == FUXI_PIXFMT_X422) {
        /* 10-bit video range in MSB-aligned 16-bit container: white=940<<6=0xEB00, black=64<<6=0x1000 */
        return is_front ? 0xEB00u : 0x1000u;
    }
    /* 10-bit full range: white=1023<<6=0xFFC0, black=0 */
    return is_front ? 0xFFC0u : 0x0000u;
}

static inline void fuxi_camera_fill_nv12_10bit(uint8_t *y_plane, size_t y_stride,
                                               uint8_t *uv_plane, size_t uv_stride,
                                               uint32_t width, uint32_t height,
                                               uint32_t pixfmt, int is_front) {
    const uint16_t y_val = fuxi_camera_luma10_for_role(pixfmt, is_front);
    const uint16_t uv_val = 0x8000u; /* neutral 10-bit chroma (512 << 6) */
    if (y_plane && y_stride >= (size_t)width * 2u) {
        for (uint32_t row = 0; row < height; ++row) {
            uint16_t *dst = (uint16_t *)(y_plane + (size_t)row * y_stride);
            for (uint32_t col = 0; col < width; ++col) {
                dst[col] = y_val;
            }
        }
    }
    const uint32_t uv_h = (pixfmt == FUXI_PIXFMT_X422) ? height : ((height + 1u) / 2u);
    const uint32_t uv_samples = (width + 1u) & ~1u;
    if (uv_plane && uv_stride >= (size_t)uv_samples * 2u) {
        for (uint32_t row = 0; row < uv_h; ++row) {
            uint16_t *dst = (uint16_t *)(uv_plane + (size_t)row * uv_stride);
            for (uint32_t col = 0; col < uv_samples; ++col) {
                dst[col] = uv_val;
            }
        }
    }
}

static inline uint8_t fuxi_camera_luma_for_role(uint32_t pixfmt, int is_front) {
    if (pixfmt == FUXI_PIXFMT_420V) {
        return is_front ? 235u : 16u; /* BT.709 / video-range white vs black */
    }
    return is_front ? 255u : 0u;      /* full-range white vs black */
}

static inline void fuxi_camera_fill_nv12(uint8_t *y_plane, size_t y_stride,
                                         uint8_t *uv_plane, size_t uv_stride,
                                         uint32_t width, uint32_t height,
                                         uint32_t pixfmt, int is_front) {
    const uint8_t y_val = fuxi_camera_luma_for_role(pixfmt, is_front);
    const uint8_t uv_val = 128u; /* neutral chroma (zero saturation) */
    if (y_plane && y_stride >= width) {
        for (uint32_t row = 0; row < height; ++row) {
            memset(y_plane + (size_t)row * y_stride, y_val, width);
        }
    }
    const uint32_t uv_h = (height + 1u) / 2u;
    const uint32_t uv_w = (width + 1u) & ~1u;
    if (uv_plane && uv_stride >= uv_w) {
        for (uint32_t row = 0; row < uv_h; ++row) {
            memset(uv_plane + (size_t)row * uv_stride, uv_val, uv_w);
        }
    }
}

static inline void fuxi_camera_fill_bgra(uint8_t *base, size_t stride,
                                         uint32_t width, uint32_t height,
                                         int is_front) {
    const uint32_t px = is_front ? 0xFFFFFFFFu : 0xFF000000u; /* B,G,R,A in little-endian */
    if (!base || stride < (size_t)width * 4u) return;
    for (uint32_t row = 0; row < height; ++row) {
        uint32_t *dst = (uint32_t *)(base + (size_t)row * stride);
        for (uint32_t col = 0; col < width; ++col) {
            dst[col] = px;
        }
    }
}

#endif /* FUXI_CAMERA_FILL_H */
