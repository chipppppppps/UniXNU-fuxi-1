// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// fuxi: minimal boot log contract for build-sheng-source-storage.py.
// State 3 signals no UFS boot log window is configured; nothing writes to storage.

#include <stdint.h>

extern void boot_log_tick(unsigned now) __attribute__((weak_import));
extern volatile uint32_t boot_log_state __attribute__((weak_import));
extern volatile uint32_t boot_log_rounds __attribute__((weak_import));
extern volatile uint32_t boot_log_errors __attribute__((weak_import));
extern const char *volatile boot_log_open_refusal __attribute__((weak_import));

volatile uint32_t boot_log_state = 3;
volatile uint32_t boot_log_rounds;
volatile uint32_t boot_log_errors;
const char *volatile boot_log_open_refusal = "fuxi: no boot log configured";

void
boot_log_tick(unsigned now)
{
	(void)now;
}
