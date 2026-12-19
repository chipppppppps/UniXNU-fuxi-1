// USB benchmark only. One writer, the gesture thread. No thread pointers retained.
#pragma once
struct Worker572 {
    uint64_t tid;
    char name[64];
    unsigned process, last, cpu, switches, total;
    uint8_t samples[128]; // 0 missing, 1 idle, 2 switched, 3 >100us CPU, 4 runnable
};
struct Workers572 { unsigned n, overflow; struct Worker572 w[128]; };
#ifdef __cplusplus
extern "C"
#endif
void fuxi_profile571(uint32_t *, struct Workers572 *, unsigned);
