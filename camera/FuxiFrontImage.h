// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// Synthetic NV12 grayscale steps for the front fallback stream.
#define FUXI_FRONT_IMG_W 2u
#define FUXI_FRONT_IMG_H 2u
static const uint8_t kFuxiFrontImgY[] = {16, 89, 162, 235};
static const uint8_t kFuxiFrontImgUV[] = {128, 128};
