// SPDX-License-Identifier: BSD-2-Clause-Patent
// Pixel buffer fill helpers for Fuxi Camera HAL:
//   - Front camera (PortTypeFrontSuperWide): embedded 384x384 static NV12 reference image
//   - Rear camera  (PortTypeBack):           vivid royal blue solid frame
// Kept pure C so host ASan+UBSan tests (package/tests/camera_fill_host.c) can verify every pixel format.
#ifndef FUXI_CAMERA_FILL_H
#define FUXI_CAMERA_FILL_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "FuxiFrontImage.h"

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

static inline uint8_t fuxi_camera_full_to_video_y(uint8_t y) {
    return (uint8_t)(16u + (((uint32_t)y * 219u + 127u) / 255u));
}

static inline uint8_t fuxi_camera_full_to_video_c(uint8_t c) {
    return (uint8_t)(16u + (((uint32_t)c * 224u + 127u) / 255u));
}

static inline uint32_t fuxi_camera_yuv_to_bgra(uint8_t y, uint8_t cb, uint8_t cr) {
    int32_t yy = (int32_t)y;
    int32_t u = (int32_t)cb - 128;
    int32_t v = (int32_t)cr - 128;
    int32_t r = yy + ((359 * v + 128) >> 8);
    int32_t g = yy - ((88 * u + 183 * v + 128) >> 8);
    int32_t b = yy + ((454 * u + 128) >> 8);
    if (r < 0) r = 0; else if (r > 255) r = 255;
    if (g < 0) g = 0; else if (g > 255) g = 255;
    if (b < 0) b = 0; else if (b > 255) b = 255;
    return 0xFF000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static inline uint16_t fuxi_camera_luma10_for_role(uint32_t pixfmt, int is_front) {
    if (pixfmt == FUXI_PIXFMT_X420 || pixfmt == FUXI_PIXFMT_X422) {
        /* 10-bit video range in MSB-aligned 16-bit container: white=940<<6=0xEB00, blue=368<<6=0x5C00 */
        return is_front ? 0xEB00u : 0x5C00u;
    }
    /* 10-bit full range: white=1023<<6=0xFFC0, blue=360<<6=0x5A00 */
    return is_front ? 0xFFC0u : 0x5A00u;
}

static inline void fuxi_camera_chroma10_for_role(int is_front, uint16_t *cb_out, uint16_t *cr_out) {
    if (is_front) {
        *cb_out = 0x8000u; /* neutral 10-bit chroma (512 << 6) */
        *cr_out = 0x8000u;
    } else {
        *cb_out = 0xDC00u; /* vivid blue Cb (~880 << 6) */
        *cr_out = 0x5A00u; /* vivid blue Cr (~360 << 6) */
    }
}

static inline void fuxi_camera_fill_nv12_10bit(uint8_t *y_plane, size_t y_stride,
                                               uint8_t *uv_plane, size_t uv_stride,
                                               uint32_t width, uint32_t height,
                                               uint32_t pixfmt, int is_front) {
    const uint32_t uv_h = (pixfmt == FUXI_PIXFMT_X422) ? height : ((height + 1u) / 2u);
    const uint32_t uv_samples = (width + 1u) & ~1u;
    if (is_front && width > 0u && height > 0u) {
        const int video_range = (pixfmt == FUXI_PIXFMT_X420 || pixfmt == FUXI_PIXFMT_X422);
        if (y_plane && y_stride >= (size_t)width * 2u) {
            uint16_t row_buf[5120];
            uint32_t prev_sy = UINT32_MAX;
            for (uint32_t row = 0; row < height; ++row) {
                uint32_t sy = (uint32_t)(((uint64_t)row * FUXI_FRONT_IMG_H) / height);
                uint8_t *dst_bytes = y_plane + (size_t)row * y_stride;
                if (width <= 5120u) {
                    if (sy != prev_sy) {
                        const uint8_t *src_row = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                        for (uint32_t col = 0; col < width; ++col) {
                            uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                            uint8_t y8 = video_range ? fuxi_camera_full_to_video_y(src_row[sx]) : src_row[sx];
                            row_buf[col] = (uint16_t)(((uint16_t)y8 << 8) & 0xFFC0u);
                        }
                        prev_sy = sy;
                    }
                    memcpy(dst_bytes, row_buf, (size_t)width * 2u);
                } else {
                    const uint8_t *src_row = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                    uint16_t *dst = (uint16_t *)dst_bytes;
                    for (uint32_t col = 0; col < width; ++col) {
                        uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                        uint8_t y8 = video_range ? fuxi_camera_full_to_video_y(src_row[sx]) : src_row[sx];
                        dst[col] = (uint16_t)(((uint16_t)y8 << 8) & 0xFFC0u);
                    }
                }
            }
        }
        if (uv_plane && uv_stride >= (size_t)uv_samples * 2u && uv_h > 0u) {
            const uint32_t src_uv_h = FUXI_FRONT_IMG_H / 2u;
            const uint32_t src_uv_pairs = FUXI_FRONT_IMG_W / 2u;
            const uint32_t dst_pairs = uv_samples / 2u;
            uint16_t row_buf[5120];
            uint32_t prev_sy = UINT32_MAX;
            for (uint32_t row = 0; row < uv_h; ++row) {
                uint32_t sy = (uint32_t)(((uint64_t)row * src_uv_h) / uv_h);
                uint8_t *dst_bytes = uv_plane + (size_t)row * uv_stride;
                if (uv_samples <= 5120u) {
                    if (sy != prev_sy) {
                        const uint8_t *src_row = kFuxiFrontImgUV + (size_t)sy * FUXI_FRONT_IMG_W;
                        for (uint32_t p = 0; p < dst_pairs; ++p) {
                            uint32_t sp = (uint32_t)(((uint64_t)p * src_uv_pairs) / dst_pairs);
                            uint8_t cb8 = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u]) : src_row[sp * 2u];
                            uint8_t cr8 = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u + 1u]) : src_row[sp * 2u + 1u];
                            row_buf[p * 2u] = (uint16_t)(((uint16_t)cb8 << 8) & 0xFFC0u);
                            row_buf[p * 2u + 1u] = (uint16_t)(((uint16_t)cr8 << 8) & 0xFFC0u);
                        }
                        prev_sy = sy;
                    }
                    memcpy(dst_bytes, row_buf, (size_t)uv_samples * 2u);
                } else {
                    const uint8_t *src_row = kFuxiFrontImgUV + (size_t)sy * FUXI_FRONT_IMG_W;
                    uint16_t *dst = (uint16_t *)dst_bytes;
                    for (uint32_t p = 0; p < dst_pairs; ++p) {
                        uint32_t sp = (uint32_t)(((uint64_t)p * src_uv_pairs) / dst_pairs);
                        uint8_t cb8 = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u]) : src_row[sp * 2u];
                        uint8_t cr8 = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u + 1u]) : src_row[sp * 2u + 1u];
                        dst[p * 2u] = (uint16_t)(((uint16_t)cb8 << 8) & 0xFFC0u);
                        dst[p * 2u + 1u] = (uint16_t)(((uint16_t)cr8 << 8) & 0xFFC0u);
                    }
                }
            }
        }
        return;
    }

    const uint16_t y_val = fuxi_camera_luma10_for_role(pixfmt, is_front);
    uint16_t cb_val = 0x8000u, cr_val = 0x8000u;
    fuxi_camera_chroma10_for_role(is_front, &cb_val, &cr_val);
    if (y_plane && y_stride >= (size_t)width * 2u) {
        for (uint32_t row = 0; row < height; ++row) {
            uint16_t *dst = (uint16_t *)(y_plane + (size_t)row * y_stride);
            for (uint32_t col = 0; col < width; ++col) {
                dst[col] = y_val;
            }
        }
    }
    if (uv_plane && uv_stride >= (size_t)uv_samples * 2u) {
        for (uint32_t row = 0; row < uv_h; ++row) {
            uint16_t *dst = (uint16_t *)(uv_plane + (size_t)row * uv_stride);
            for (uint32_t col = 0; col < uv_samples; col += 2u) {
                dst[col] = cb_val;
                dst[col + 1u] = cr_val;
            }
        }
    }
}

static inline uint8_t fuxi_camera_luma_for_role(uint32_t pixfmt, int is_front) {
    if (pixfmt == FUXI_PIXFMT_420V) {
        return is_front ? 235u : 92u; /* BT.709 / video-range white vs vivid blue */
    }
    return is_front ? 255u : 90u;     /* full-range white vs vivid blue */
}

static inline void fuxi_camera_chroma_for_role(int is_front, uint8_t *cb_out, uint8_t *cr_out) {
    if (is_front) {
        *cb_out = 128u; /* neutral white */
        *cr_out = 128u;
    } else {
        *cb_out = 220u; /* vivid royal blue */
        *cr_out = 90u;
    }
}

static inline void fuxi_camera_fill_nv12(uint8_t *y_plane, size_t y_stride,
                                         uint8_t *uv_plane, size_t uv_stride,
                                         uint32_t width, uint32_t height,
                                         uint32_t pixfmt, int is_front) {
    const uint32_t uv_h = (height + 1u) / 2u;
    const uint32_t uv_w = (width + 1u) & ~1u;
    if (is_front && width > 0u && height > 0u) {
        const int video_range = (pixfmt == FUXI_PIXFMT_420V);
        if (y_plane && y_stride >= width) {
            uint8_t row_buf[5120];
            uint32_t prev_sy = UINT32_MAX;
            for (uint32_t row = 0; row < height; ++row) {
                uint32_t sy = (uint32_t)(((uint64_t)row * FUXI_FRONT_IMG_H) / height);
                uint8_t *dst = y_plane + (size_t)row * y_stride;
                if (width <= 5120u) {
                    if (sy != prev_sy) {
                        const uint8_t *src_row = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                        if (video_range) {
                            for (uint32_t col = 0; col < width; ++col) {
                                uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                                row_buf[col] = fuxi_camera_full_to_video_y(src_row[sx]);
                            }
                        } else {
                            for (uint32_t col = 0; col < width; ++col) {
                                uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                                row_buf[col] = src_row[sx];
                            }
                        }
                        prev_sy = sy;
                    }
                    memcpy(dst, row_buf, width);
                } else {
                    const uint8_t *src_row = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                    for (uint32_t col = 0; col < width; ++col) {
                        uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                        dst[col] = video_range ? fuxi_camera_full_to_video_y(src_row[sx]) : src_row[sx];
                    }
                }
            }
        }
        if (uv_plane && uv_stride >= uv_w && uv_h > 0u) {
            const uint32_t src_uv_h = FUXI_FRONT_IMG_H / 2u;
            const uint32_t src_uv_pairs = FUXI_FRONT_IMG_W / 2u;
            const uint32_t dst_pairs = uv_w / 2u;
            uint8_t row_buf[5120];
            uint32_t prev_sy = UINT32_MAX;
            for (uint32_t row = 0; row < uv_h; ++row) {
                uint32_t sy = (uint32_t)(((uint64_t)row * src_uv_h) / uv_h);
                uint8_t *dst = uv_plane + (size_t)row * uv_stride;
                if (uv_w <= 5120u) {
                    if (sy != prev_sy) {
                        const uint8_t *src_row = kFuxiFrontImgUV + (size_t)sy * FUXI_FRONT_IMG_W;
                        if (video_range) {
                            for (uint32_t p = 0; p < dst_pairs; ++p) {
                                uint32_t sp = (uint32_t)(((uint64_t)p * src_uv_pairs) / dst_pairs);
                                row_buf[p * 2u] = fuxi_camera_full_to_video_c(src_row[sp * 2u]);
                                row_buf[p * 2u + 1u] = fuxi_camera_full_to_video_c(src_row[sp * 2u + 1u]);
                            }
                        } else {
                            for (uint32_t p = 0; p < dst_pairs; ++p) {
                                uint32_t sp = (uint32_t)(((uint64_t)p * src_uv_pairs) / dst_pairs);
                                row_buf[p * 2u] = src_row[sp * 2u];
                                row_buf[p * 2u + 1u] = src_row[sp * 2u + 1u];
                            }
                        }
                        prev_sy = sy;
                    }
                    memcpy(dst, row_buf, uv_w);
                } else {
                    const uint8_t *src_row = kFuxiFrontImgUV + (size_t)sy * FUXI_FRONT_IMG_W;
                    for (uint32_t p = 0; p < dst_pairs; ++p) {
                        uint32_t sp = (uint32_t)(((uint64_t)p * src_uv_pairs) / dst_pairs);
                        dst[p * 2u] = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u]) : src_row[sp * 2u];
                        dst[p * 2u + 1u] = video_range ? fuxi_camera_full_to_video_c(src_row[sp * 2u + 1u]) : src_row[sp * 2u + 1u];
                    }
                }
            }
        }
        return;
    }

    const uint8_t y_val = fuxi_camera_luma_for_role(pixfmt, is_front);
    uint8_t cb_val = 128u, cr_val = 128u;
    fuxi_camera_chroma_for_role(is_front, &cb_val, &cr_val);
    if (y_plane && y_stride >= width) {
        for (uint32_t row = 0; row < height; ++row) {
            memset(y_plane + (size_t)row * y_stride, y_val, width);
        }
    }
    if (uv_plane && uv_stride >= uv_w) {
        for (uint32_t row = 0; row < uv_h; ++row) {
            uint8_t *dst = uv_plane + (size_t)row * uv_stride;
            if (cb_val == cr_val) {
                memset(dst, cb_val, uv_w);
            } else {
                for (uint32_t col = 0; col < uv_w; col += 2u) {
                    dst[col] = cb_val;
                    dst[col + 1u] = cr_val;
                }
            }
        }
    }
}

static inline void fuxi_camera_fill_bgra(uint8_t *base, size_t stride,
                                         uint32_t width, uint32_t height,
                                         int is_front) {
    if (!base || stride < (size_t)width * 4u) return;
    if (is_front && width > 0u && height > 0u) {
        uint32_t row_buf[5120];
        uint32_t prev_sy = UINT32_MAX;
        for (uint32_t row = 0; row < height; ++row) {
            uint32_t sy = (uint32_t)(((uint64_t)row * FUXI_FRONT_IMG_H) / height);
            uint8_t *dst_bytes = base + (size_t)row * stride;
            if (width <= 5120u) {
                if (sy != prev_sy) {
                    const uint8_t *src_y = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                    const uint8_t *src_uv = kFuxiFrontImgUV + (size_t)(sy / 2u) * FUXI_FRONT_IMG_W;
                    for (uint32_t col = 0; col < width; ++col) {
                        uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                        uint32_t cx = (sx / 2u) * 2u;
                        row_buf[col] = fuxi_camera_yuv_to_bgra(src_y[sx], src_uv[cx], src_uv[cx + 1u]);
                    }
                    prev_sy = sy;
                }
                memcpy(dst_bytes, row_buf, (size_t)width * 4u);
            } else {
                const uint8_t *src_y = kFuxiFrontImgY + (size_t)sy * FUXI_FRONT_IMG_W;
                const uint8_t *src_uv = kFuxiFrontImgUV + (size_t)(sy / 2u) * FUXI_FRONT_IMG_W;
                uint32_t *dst = (uint32_t *)dst_bytes;
                for (uint32_t col = 0; col < width; ++col) {
                    uint32_t sx = (uint32_t)(((uint64_t)col * FUXI_FRONT_IMG_W) / width);
                    uint32_t cx = (sx / 2u) * 2u;
                    dst[col] = fuxi_camera_yuv_to_bgra(src_y[sx], src_uv[cx], src_uv[cx + 1u]);
                }
            }
        }
        return;
    }
    /* Little-endian BGRA: vivid royal blue=(B=0xE6,G=0x64,R=0x1E,A=0xFF) */
    const uint32_t px = is_front ? 0xFFFFFFFFu : 0xFF1E64E6u;
    for (uint32_t row = 0; row < height; ++row) {
        uint32_t *dst = (uint32_t *)(base + (size_t)row * stride);
        for (uint32_t col = 0; col < width; ++col) {
            dst[col] = px;
        }
    }
}

#endif /* FUXI_CAMERA_FILL_H */
