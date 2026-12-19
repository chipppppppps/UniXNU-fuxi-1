/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Host ASan/UBSan test for WCN7850 2.4 GHz BT/Wi-Fi coexistence LE scan clamping
 * (legacy 0x200B & extended 0x2041) and H4 boundary reassembly + restore. */
#include "qbt_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;
#define CHECK(cond)                                                               \
  do {                                                                            \
    g_checks++;                                                                   \
    if (!(cond)) {                                                                \
      fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);             \
      exit(1);                                                                    \
    }                                                                             \
  } while (0)

struct MockUart {
  uint64_t time_ns;
  uint8_t tx_buf[4096];
  size_t tx_len;
  uint8_t rx_buf[4096];
  size_t rx_len;
};

static void *m_alloc(void *ctx, size_t n) { (void)ctx; return calloc(1, n); }
static void m_free(void *ctx, void *p, size_t n) { (void)ctx; (void)n; free(p); }
static uint64_t m_now(void *ctx) { return ((struct MockUart *)ctx)->time_ns; }
static size_t m_uart_write(void *ctx, const uint8_t *p, size_t n) {
  struct MockUart *u = (struct MockUart *)ctx;
  if (u->tx_len + n > sizeof(u->tx_buf)) return 0;
  memcpy(u->tx_buf + u->tx_len, p, n);
  u->tx_len += n;
  return n;
}
static bool m_uart_drained(void *ctx) { (void)ctx; return true; }
static int m_uart_speed(void *ctx, uint32_t b) { (void)ctx; (void)b; return 0; }
static int m_uart_flow(void *ctx, bool en) { (void)ctx; (void)en; return 0; }
static int m_clock(void *ctx, bool en) { (void)ctx; (void)en; return 0; }
static void m_pump(void *ctx) { (void)ctx; }
static void m_wait(void *ctx, uint64_t t) { ((struct MockUart *)ctx)->time_ns = t; }
static size_t m_receive(void *ctx, const uint8_t *p, size_t n) {
  struct MockUart *u = (struct MockUart *)ctx;
  if (u->rx_len + n > sizeof(u->rx_buf)) return 0;
  memcpy(u->rx_buf + u->rx_len, p, n);
  u->rx_len += n;
  return n;
}
static int m_fw_get(void *ctx, const char *name, const uint8_t **d, size_t *s) {
  (void)ctx; (void)name; (void)d; (void)s; return -ENOENT;
}
static void m_fw_put(void *ctx, const uint8_t *d, size_t s) { (void)ctx; (void)d; (void)s; }

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | ((uint16_t)p[1] << 8)); }

static void test_pure_clamp_legacy_200b(void) {
  /* Active scan: interval=48 (30 ms), window=48 (30 ms, 100% duty) ->
   * window capped to 16 (10 ms), interval >= 16 * 5 = 80 (50 ms, 20% duty). */
  uint8_t active[10] = { 0x0b, 0x20, 0x07, 0x01, 0x30, 0x00, 0x30, 0x00, 0x01, 0x00 };
  CHECK(!qbt_coex_clamp_le_scan_cmd(active, sizeof(active), false));
  CHECK(qbt_coex_clamp_le_scan_cmd(active, sizeof(active), true));
  CHECK(rd16(active + 4) == 80u);
  CHECK(rd16(active + 6) == 16u);
  /* Already clamped -> second pass returns false (no change). */
  CHECK(!qbt_coex_clamp_le_scan_cmd(active, sizeof(active), true));

  /* Passive scan: interval=64 (40 ms), window=32 (20 ms, 50% duty) ->
   * window capped to 16 (10 ms), interval >= 16 * 10 = 160 (100 ms, 10% duty). */
  uint8_t passive[10] = { 0x0b, 0x20, 0x07, 0x00, 0x40, 0x00, 0x20, 0x00, 0x00, 0x00 };
  CHECK(qbt_coex_clamp_le_scan_cmd(passive, sizeof(passive), true));
  CHECK(rd16(passive + 4) == 160u);
  CHECK(rd16(passive + 6) == 16u);

  /* Malformed length must be ignored safely. */
  uint8_t bad[9] = { 0x0b, 0x20, 0x06, 0x01, 0x30, 0x00, 0x30, 0x00, 0x01 };
  CHECK(!qbt_coex_clamp_le_scan_cmd(bad, sizeof(bad), true));
}

static void test_pure_clamp_ext_2041(void) {
  /* Extended scan (0x2041) with BOTH 1M (0x01) active and Coded (0x04) passive PHYs:
   * plen = 3 + 2 * 5 = 13 -> total = 16 bytes. */
  uint8_t ext[16] = {
    0x41, 0x20, 13,
    0x01, 0x00, 0x05,            /* own=random, filter=0, phys=1M|Coded */
    0x01, 0x20, 0x00, 0x20, 0x00,/* 1M: active, interval=32, window=32 */
    0x00, 0x50, 0x00, 0x30, 0x00 /* Coded: passive, interval=80, window=48 */
  };
  CHECK(qbt_coex_clamp_le_scan_cmd(ext, sizeof(ext), true));
  /* 1M active -> window=16, interval=80 (20%) */
  CHECK(rd16(ext + 7) == 80u);
  CHECK(rd16(ext + 9) == 16u);
  /* Coded passive -> window=16, interval=160 (10%) */
  CHECK(rd16(ext + 12) == 160u);
  CHECK(rd16(ext + 14) == 16u);

  /* Single 1M PHY passive already compliant (interval=200, window=10 -> 5%) -> untouched. */
  uint8_t ok[11] = {
    0x41, 0x20, 8,
    0x01, 0x00, 0x01,
    0x00, 200, 0, 10, 0
  };
  CHECK(!qbt_coex_clamp_le_scan_cmd(ok, sizeof(ok), true));

  /* Unknown PHY bit (0x02) -> untouched safely. */
  uint8_t rfu[11] = { 0x41, 0x20, 8, 0x01, 0x00, 0x02, 0x01, 0x10, 0x00, 0x10, 0x00 };
  CHECK(!qbt_coex_clamp_le_scan_cmd(rfu, sizeof(rfu), true));
}

static void test_streaming_reassembly_and_restore(void) {
  struct MockUart u;
  memset(&u, 0, sizeof(u));
  struct qbt_platform ops = {
    &u, m_alloc, m_free, m_now, m_uart_write, m_uart_drained,
    m_uart_speed, m_uart_flow, m_clock, m_pump, m_wait, m_receive,
    m_fw_get, m_fw_put, NULL, NULL
  };
  struct qbt *q = qbt_create(&ops);
  CHECK(q != NULL);
  q->info.state = 2; /* ready */
  qbt_set_service(q, true);

  /* Enable AWDL ch 6 coex BEFORE bluetoothd sends 0x2041 split across 1..3 B chunks. */
  qbt_set_wifi_coex(q, true);

  const uint8_t orig_h4[12] = {
    0x01, 0x41, 0x20, 0x08,      /* H4 cmd 0x2041 plen=8 */
    0x01, 0x00, 0x01,            /* 1M PHY */
    0x01, 0x30, 0x00, 0x30, 0x00 /* active, interval=48, window=48 */
  };
  /* Feed across weird split boundaries: 1 B, 2 B, 3 B, 1 B, rest. */
  CHECK(qbt_transmit(q, orig_h4 + 0, 1) == 0);
  CHECK(qbt_transmit(q, orig_h4 + 1, 2) == 0);
  CHECK(qbt_transmit(q, orig_h4 + 3, 3) == 0);
  CHECK(qbt_transmit(q, orig_h4 + 6, 1) == 0);
  CHECK(qbt_transmit(q, orig_h4 + 7, 5) == 0);

  qbt_step(q);
  CHECK(u.tx_len == 12u);
  CHECK(u.tx_buf[0] == 0x01 && u.tx_buf[1] == 0x41 && u.tx_buf[2] == 0x20);
  CHECK(rd16(u.tx_buf + 8) == 80u);  /* clamped interval */
  CHECK(rd16(u.tx_buf + 10) == 16u); /* clamped window */
  CHECK(q->stats.coex_clamps == 1u);

  /* Turn coex OFF -> qbt_step must automatically transmit original unclamped 0x2041! */
  u.tx_len = 0;
  qbt_set_wifi_coex(q, false);
  qbt_step(q);
  CHECK(u.tx_len == 12u);
  CHECK(memcmp(u.tx_buf, orig_h4, 12u) == 0);
  CHECK(q->stats.coex_restores == 1u);

  /* Controller's Command Complete for our synthetic restore must be swallowed (not forwarded to host). */
  const uint8_t cc_ev[7] = { 0x04, 0x0e, 0x04, 0x01, 0x41, 0x20, 0x00 };
  CHECK(qbt_receive(q, cc_ev, sizeof(cc_ev)) == sizeof(cc_ev));
  CHECK(u.rx_len == 0u);

  /* A subsequent normal Command Complete (from bluetoothd) IS forwarded cleanly. */
  CHECK(qbt_receive(q, cc_ev, sizeof(cc_ev)) == sizeof(cc_ev));
  CHECK(u.rx_len == sizeof(cc_ev));

  /* Turn coex ON again -> qbt_step automatically re-applies clamped 0x2041. */
  u.tx_len = 0;
  qbt_set_wifi_coex(q, true);
  qbt_step(q);
  CHECK(u.tx_len == 12u);
  CHECK(rd16(u.tx_buf + 8) == 80u && rd16(u.tx_buf + 10) == 16u);
  CHECK(q->stats.coex_clamps == 2u);

  /* Non-command ACL packet (0x02) passes untouched. */
  u.tx_len = 0;
  const uint8_t acl[9] = { 0x02, 0x01, 0x20, 0x04, 0x00, 0xde, 0xad, 0xbe, 0xef };
  CHECK(qbt_transmit(q, acl, sizeof(acl)) == 0);
  qbt_step(q);
  CHECK(u.tx_len == sizeof(acl) && memcmp(u.tx_buf, acl, sizeof(acl)) == 0);

  qbt_destroy(q);
}

static void test_inquiry_clamp_and_dup_filter(void) {
  struct MockUart u;
  memset(&u, 0, sizeof(u));
  struct qbt_platform ops = {
    &u, m_alloc, m_free, m_now, m_uart_write, m_uart_drained,
    m_uart_speed, m_uart_flow, m_clock, m_pump, m_wait, m_receive,
    m_fw_get, m_fw_put, NULL, NULL
  };
  struct qbt *q = qbt_create(&ops);
  CHECK(q != NULL);
  q->info.state = 2;
  qbt_set_service(q, true);

  /* 1. Host sends 0x2041 (96/48 active) then 0x2042 (enable=1, dup=1, dur=0, per=0). */
  const uint8_t p41[12] = { 0x01, 0x41, 0x20, 0x08, 0x01, 0x00, 0x01, 0x01, 0x60, 0x00, 0x30, 0x00 };
  const uint8_t p42[10] = { 0x01, 0x42, 0x20, 0x06, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00 };
  CHECK(qbt_transmit(q, p41, sizeof(p41)) == 0);
  qbt_step(q);
  CHECK(u.tx_len == 12u && rd16(u.tx_buf + 8) == 96u && rd16(u.tx_buf + 10) == 48u);
  u.tx_len = 0;
  CHECK(qbt_transmit(q, p42, sizeof(p42)) == 0);
  qbt_step(q);
  /* Continuous dup=1 must be rewritten to dup=0. */
  CHECK(u.tx_len == 10u && u.tx_buf[4] == 1u && u.tx_buf[5] == 0u);

  /* 2. Host sends HCI_Inquiry (0x0401): triggers 3-step 0x2042(0) -> 0x2041(clamped) -> 0x2042(1). */
  const uint8_t inq[9] = { 0x01, 0x01, 0x04, 0x05, 0x33, 0x8b, 0x9e, 0x04, 0x40 };
  const uint8_t cc42[7] = { 0x04, 0x0e, 0x04, 0x01, 0x42, 0x20, 0x00 };
  const uint8_t cc41[7] = { 0x04, 0x0e, 0x04, 0x01, 0x41, 0x20, 0x00 };
  u.tx_len = 0;
  CHECK(qbt_transmit(q, inq, sizeof(inq)) == 0);
  qbt_step(q); /* Step 1: 0x2042(enable=0) */
  CHECK(u.tx_len == 10u && u.tx_buf[1] == 0x42 && u.tx_buf[4] == 0u);
  CHECK(qbt_receive(q, cc42, sizeof(cc42)) == sizeof(cc42) && u.rx_len == 0u);
  u.tx_len = 0;
  qbt_step(q); /* Step 2: 0x2041(clamped: iv=96, w=16) */
  CHECK(u.tx_len == 12u && u.tx_buf[1] == 0x41 && rd16(u.tx_buf + 8) == 96u && rd16(u.tx_buf + 10) == 16u);
  CHECK(qbt_receive(q, cc41, sizeof(cc41)) == sizeof(cc41) && u.rx_len == 0u);
  u.tx_len = 0;
  qbt_step(q); /* Step 3: 0x2042(enable=1, dup=0) */
  CHECK(u.tx_len == 10u && u.tx_buf[1] == 0x42 && u.tx_buf[4] == 1u && u.tx_buf[5] == 0u);
  CHECK(qbt_receive(q, cc42, sizeof(cc42)) == sizeof(cc42) && u.rx_len == 0u);
  u.tx_len = 0;
  qbt_step(q); /* Host's 0x0401 Inquiry now goes out cleanly */
  CHECK(u.tx_len == 9u && u.tx_buf[1] == 0x01 && u.tx_buf[2] == 0x04);

  /* 3. Inquiry Complete (0x01) restores 0x2041 (96/48) via 3-step sequence. */
  const uint8_t iq_done[4] = { 0x04, 0x01, 0x01, 0x00 };
  CHECK(qbt_receive(q, iq_done, sizeof(iq_done)) == sizeof(iq_done) && u.rx_len == sizeof(iq_done));
  u.tx_len = 0; u.rx_len = 0;
  qbt_step(q); /* Step 1: 0x2042(0) */
  CHECK(u.tx_len == 10u && u.tx_buf[1] == 0x42 && u.tx_buf[4] == 0u);
  CHECK(qbt_receive(q, cc42, sizeof(cc42)) == sizeof(cc42) && u.rx_len == 0u);
  u.tx_len = 0;
  qbt_step(q); /* Step 2: 0x2041(96/48 restored) */
  CHECK(u.tx_len == 12u && u.tx_buf[1] == 0x41 && rd16(u.tx_buf + 8) == 96u && rd16(u.tx_buf + 10) == 48u);
  CHECK(qbt_receive(q, cc41, sizeof(cc41)) == sizeof(cc41) && u.rx_len == 0u);
  u.tx_len = 0;
  qbt_step(q); /* Step 3: 0x2042(1) */
  CHECK(u.tx_len == 10u && u.tx_buf[1] == 0x42 && u.tx_buf[4] == 1u);
  CHECK(qbt_receive(q, cc42, sizeof(cc42)) == sizeof(cc42) && u.rx_len == 0u);

  qbt_destroy(q);
}

int main(void) {
  test_pure_clamp_legacy_200b();
  test_pure_clamp_ext_2041();
  test_streaming_reassembly_and_restore();
  test_inquiry_clamp_and_dup_filter();
  printf("PASS: qbt coex_test (%d checks)\n", g_checks);
  return 0;
}
