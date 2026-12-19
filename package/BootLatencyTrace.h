/* SPDX-License-Identifier: MIT */
#ifndef BOOT_LATENCY_TRACE_H
#define BOOT_LATENCY_TRACE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Minimal no-op stub for fuxi bring-up: boot latency ring is not linked on fuxi. */
static inline void boot_latency_record(uint32_t kind, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f) {
    (void)kind; (void)a; (void)b; (void)c; (void)d; (void)e; (void)f;
}
static inline int boot_latency_enabled(void) { return 0; }
#ifdef __cplusplus
}
#endif
#endif
