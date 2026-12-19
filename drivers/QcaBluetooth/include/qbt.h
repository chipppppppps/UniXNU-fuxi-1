/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#ifndef QBT_H
#define QBT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
struct qbt;
/* All protocol entry points run on one executor. IRQ and socket producers use
 * their own queues and wake it; callbacks never reenter a command operation. */
struct qbt_platform {
    void *context;
    void *(*allocate)(void *, size_t);
    void (*release)(void *, void *, size_t);
    uint64_t (*now_ns)(void *);
    size_t (*uart_write)(void *, const uint8_t *, size_t);
    bool (*uart_drained)(void *);
    int (*uart_speed)(void *, uint32_t);
    int (*uart_flow)(void *, bool);
    /* clock(false) succeeds only with a real RX wake source armed. It may call qbt_receive and qbt_rx_wake while it
     * stops the UART; qbt_step turns the clock back on when a wake indication arrived that way. */
    int (*clock)(void *, bool);
    void (*pump)(void *);
    void (*wait_until)(void *, uint64_t);
    size_t (*receive)(void *, const uint8_t *, size_t);
    /* Returned firmware remains valid until firmware_put; NVM is copied. */
    int (*firmware_get)(void *, const char *, const uint8_t **, size_t *);
    void (*firmware_put)(void *, const uint8_t *, size_t);
    void (*log)(void *, int, const char *);
    /* Optional discovery diagnostics on the executor. TX means the complete
     * command reached uart_write, not that the controller acknowledged it.
     * Bytes exclude the H4 type and remain valid only during this callback. */
    void (*trace_hci)(void *, bool tx, uint8_t type, const uint8_t *, size_t);
};
enum qbt_discovery_command {
    QBT_INQUIRY,
    QBT_LE_SCAN_PARAMS,
    QBT_LE_SCAN_ENABLE,
    QBT_LE_EXT_SCAN_PARAMS,
    QBT_LE_EXT_SCAN_ENABLE,
    QBT_DISCOVERY_COMMANDS,
};
struct qbt_discovery_stats {
    uint32_t sent[QBT_DISCOVERY_COMMANDS];
    uint32_t replied[QBT_DISCOVERY_COMMANDS];
    uint8_t status[QBT_DISCOVERY_COMMANDS];
    uint32_t classic_hash[32], distinct, complete, failed, cancel, duration, limit, lap;
    uint32_t names, name_fail, eir_names, connectable, discoverable, named, scan_rsp;
    uint32_t seen[8], buckets, coex, replay, rejected, last_rc;
    uint32_t opcode, scan_type, interval, window, out_interval, out_window, enabled;
    uint32_t le_keys[64], le_count, le_ready, le_connect, le_visible, le_names;
    uint8_t le_flags[64];
    uint32_t hid, audio, vendor, le_only, nearby, inquiry_mask, inquiry_filter, mode_plus_one;
    uint32_t iq_kind[3], iq_phone, iq_audio, iq_hid, iq_near, iq_ms, iq_le, iq_req;
    uint64_t iq_start;
    uint32_t inquiry_results, le_reports, le_extended_reports;
};
struct qbt_stats {
    uint64_t tx_bytes, rx_bytes, host_bytes, delivered_bytes;
    uint64_t commands, timeouts, malformed, unmatched_events;
    uint64_t wake_ind, wake_ack, sleep_ind, wake_retries, clock_sleeps;
    uint64_t backpressure, tx_rejected, resets;
    uint64_t tlv_sent, tlv_acks, tlv_final_status, hardware_errors, last_hardware_error;
    /* clock_reverts: stops undone because a wake indication arrived inside clock(false).
     * tx_refused: writes an idle UART did not take. */
    uint64_t clock_reverts, tx_refused;
    uint64_t coex_clamps, coex_restores;
    struct qbt_discovery_stats discovery;
};
struct qbt_info {
    unsigned state; /* 0 off, 1 initializing, 2 ready, 3 failed */
    int error;
    uint32_t baud, product, soc;
    uint16_t rom, patch;
    char firmware[64];
};
struct qbt *qbt_create(const struct qbt_platform *);
void qbt_destroy(struct qbt *);
/* Returns consumed input; the UART retains unconsumed bytes under backpressure. */
size_t qbt_receive(struct qbt *, const uint8_t *, size_t);
/* Atomic enqueue: 0 accepted, negative errno leaves ownership with the caller. */
int qbt_transmit(struct qbt *, const uint8_t *, size_t);
size_t qbt_transmit_capacity(const struct qbt *);
void qbt_step(struct qbt *);
uint64_t qbt_deadline(const struct qbt *);
void qbt_set_service(struct qbt *, bool);
void qbt_rx_wake(struct qbt *);
/* Abort command waiters promptly after a UART/DMA fault on the executor. */
void qbt_fail(struct qbt *, int error);
/* address uses display/network order; the Linux adapter converts to bdaddr_t. */
int qbt_boot(struct qbt *, uint32_t baud, const uint8_t address[6]);
int qbt_shutdown(struct qbt *);
void qbt_get_info(const struct qbt *, struct qbt_info *);
void qbt_get_stats(const struct qbt *, struct qbt_stats *);
/* 2.4 GHz Wi-Fi / AWDL ch 6 coexistence: clamps LE scan parameters (0x200B & 0x2041)
 * to window <= 10 ms (16 * 0.625 ms) and duty <= 10% passive / <= 20% active,
 * restoring the host's last unclamped scan parameters when active clears. */
void qbt_set_wifi_coex(struct qbt *, bool active);
bool qbt_coex_clamp_le_scan_cmd(uint8_t *cmd, size_t len, bool coex_active);
#ifdef __cplusplus
}
#endif
#endif
