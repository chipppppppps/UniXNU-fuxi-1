/* SPDX-License-Identifier: GPL-2.0-only */
/* H4 framing and Qualcomm IBS, following Linux hci_qca and h4_recv_buf.
 * Byte storage is bounded. The executor sleeps on actual work/deadline events. */
#include "qbt_internal.h"
#include <stdarg.h>
#define SLEEP_IND 0xfe
#define WAKE_IND 0xfd
#define WAKE_ACK 0xfc
static uint64_t now(struct qbt *q) { return q->ops.now_ns(q->ops.context); }
static bool drained(struct qbt *q) { return q->ops.uart_drained(q->ops.context); }
static int clock_on(struct qbt *q) {
    if (q->clock_on) return 0;
    int e = q->ops.clock(q->ops.context, true);
    if (!e) q->clock_on = true;
    return e;
}
static bool flush(struct qbt *q) {
    while (q->forward_offset < q->forward_length) {
        size_t n = q->ops.receive(q->ops.context, q->forward + q->forward_offset,
                                q->forward_length - q->forward_offset);
        if (!n) { q->stats.backpressure++; return false; }
        if (n > q->forward_length - q->forward_offset) n = q->forward_length - q->forward_offset;
        q->forward_offset += (unsigned)n; q->stats.delivered_bytes += n;
    }
    q->forward_offset = q->forward_length = 0;
    return true;
}
/* An idle UART that takes nothing is not running (stopped engine, clock off below this layer). No completion will
 * announce when it runs again, so the write is tried again at the poll interval. */
static size_t uart_write(struct qbt *q, uint64_t t, const uint8_t *p, size_t n) {
    bool idle = drained(q);
    size_t used = q->ops.uart_write(q->ops.context, p, n);
    if (used) q->write_retry_at = 0;
    else if (idle) { q->write_retry_at = t + QBT_TX_POLL; q->stats.tx_refused++; }
    return used;
}
static void control(struct qbt *q, uint8_t b) {
    if (q->control_length < sizeof(q->control)) q->control[q->control_length++] = b;
    else q->stats.malformed++;
}
static int discovery_command(unsigned opcode)
{
    switch (opcode) {
    case 0x0401: return QBT_INQUIRY;
    case 0x200b: return QBT_LE_SCAN_PARAMS;
    case 0x200c: return QBT_LE_SCAN_ENABLE;
    case 0x2041: return QBT_LE_EXT_SCAN_PARAMS;
    case 0x2042: return QBT_LE_EXT_SCAN_ENABLE;
    default: return -1;
    }
}

static bool trace_command(unsigned opcode)
{
    return discovery_command(opcode) >= 0 || opcode == 0x0402 ||
        opcode == 0x0c01 || opcode == 0x0c03 || opcode == 0x0c45 || opcode == 0x2001;
}

static void trace_event(struct qbt *q, const uint8_t *p, unsigned n)
{
    if (!q->ops.trace_hci || n < 2) return;
    bool keep = p[0] == 0x01 || p[0] == 0x02 || p[0] == 0x07 ||
        p[0] == 0x10 || p[0] == 0x22 || p[0] == 0x2f;
    if (n >= 6 && (p[0] == 0x0e || p[0] == 0x0f)) {
        unsigned at = p[0] == 0x0e ? 3 : 4;
        keep = trace_command(p[at] | (unsigned)p[at + 1] << 8);
    }
    if (keep) q->ops.trace_hci(q->ops.context, false, 4, p, n);
}

static size_t tx_advance(struct qbt_tx_frame *, const uint8_t *, size_t,
                         struct qbt_discovery_stats *);

/* Reassemble only command bytes accepted by the UART. IBS and ACL payloads
 * never enter the trace, including frames split across DMA submissions. */
static void trace_tx(struct qbt *q, const uint8_t *p, size_t n,
                     struct qbt_tx_frame before)
{
    if (!q->ops.trace_hci) return;
    for (size_t i = 0; i < n; ++i) {
        bool type = before.type == 1;
        bool start = !before.type && p[i] == 1;
        (void)tx_advance(&before, p + i, 1, NULL);
        if (start) q->trace_command_length = 0;
        else if (type && q->trace_command_length < sizeof(q->trace_command))
            q->trace_command[q->trace_command_length++] = p[i];
        if (type && !before.type && q->trace_command_length >= 3) {
            const uint8_t *c = q->trace_command;
            if (trace_command(c[0] | (unsigned)c[1] << 8))
                q->ops.trace_hci(q->ops.context, true, 1, c, q->trace_command_length);
            q->trace_command_length = 0;
        }
    }
}

/* AD structures are length-prefixed. Incomplete fragments are not names. */
static unsigned ad_summary(const uint8_t *p, unsigned n) {
    unsigned flags=0;
    while(n && p[0] && p[0]<n) {
        unsigned size=p[0]+1u;
        if(size>=3 && (p[1]==8 || p[1]==9)) flags|=1;
        if(size>=3 && p[1]==1 && (p[2]&3)) flags|=2;
        if (size>=4 && (p[1]==2 || p[1]==3 || p[1]==0x16)) {
            for (unsigned j=2;j+1<size;j+=2) {
                unsigned uuid=p[j]+256u*p[j+1];
                if (uuid==0x1812) flags|=8;
                if (uuid==0x184e || uuid==0x1850 || uuid==0x1853) flags|=16;
                if (p[1]==0x16) break;
            }
        }
        if (size==4 && p[1]==0x19 && (p[2]+256u*p[3])/64==15) flags|=8;
        if (size>=4 && p[1]==0xff) flags|=32;
        if (size>=3 && p[1]==1 && (p[2]&4)) flags|=64;
        n-=size; p+=size;
    }
    return flags;
}

static void discovery_event(struct qbt_discovery_stats *stats, const uint8_t *e, unsigned length)
{
    if (length >= 6 && (e[0] == 0x0e || e[0] == 0x0f)) {
        const uint8_t *opcode = e + (e[0] == 0x0e ? 3 : 4);
        int command = discovery_command(opcode[0] | (uint16_t)opcode[1] << 8);
        if (command >= 0) {
            stats->replied[command]++;
            stats->status[command] = e[e[0] == 0x0e ? 5 : 2];
        }
    } else if (length >= 3 && (e[0] == 0x02 || e[0] == 0x22 || e[0] == 0x2f)) {
        stats->iq_kind[e[0]==2 ? 0 : e[0]==0x22 ? 1 : 2] += e[2];
        if (e[0]==0x2f && e[2]==1 && length>=17) {
            unsigned major=e[12]&31;
            stats->iq_phone+=major==2;
            stats->iq_audio+=major==4;
            stats->iq_hid+=major==5;
            stats->iq_near+=e[16]!=127 && (int8_t)e[16]>=-70;
        }
        stats->inquiry_results += e[2];
        for(unsigned i=0;i<e[2] && 3+6*(i+1)<=length;i++) {
            unsigned h=2166136261u;
            for(unsigned j=0;j<6;j++) h=(h^e[3+6*i+j])*16777619u;
            unsigned k=0;
            while(k<stats->distinct && stats->classic_hash[k]!=h) k++;
            if(k==stats->distinct && k<32) stats->classic_hash[stats->distinct++]=h;
        }
        if(e[0]==0x2f && length>=17) stats->eir_names+=ad_summary(e+17,length-17)&1;
    } else if(length>=3 && e[0]==1) {
        stats->complete++; if(e[2]) stats->failed++;
    } else if(length>=9 && e[0]==7) {
        stats->names++; if(e[2]) stats->name_fail++;
    } else if (length >= 4 && e[0] == 0x3e) {
        /* Count occupied hash buckets only. Never export advertiser identifiers. */
        if (e[2] == 2 || e[2] == 13) {
            unsigned fixed = e[2] == 2 ? 10 : 24, off = 4;
            for (unsigned i=0; i<e[3] && off+fixed<=length; ++i) {
                unsigned size=fixed+e[off+fixed-(fixed==10?2:1)];
                if (off+size>length) break;
                unsigned type=e[off];
                unsigned ad=ad_summary(e+off+fixed-(fixed==10?1:0),size-fixed);
                stats->connectable+=fixed==10?(type==0 || type==1):(type&1);
                stats->scan_rsp+=fixed==10?(type==4):!!(type&8);
                stats->named+=ad&1; stats->discoverable+=(ad>>1)&1;
                unsigned a=off+(fixed==10?2:3), h=0;
                for(unsigned j=0;j<6;j++) h=h*33u+e[a+j];
                /* Join advertisement and scan response by address type and hash.
                 * Only aggregate counts leave the driver. Exclude anonymous reports. */
                if (e[a-1] != 0xff) {
                    uint32_t key=h*33u+e[a-1];
                    unsigned k=0;
                    while (k<stats->le_count && stats->le_keys[k]!=key) ++k;
                    if (k<64) {
                        if (k==stats->le_count) stats->le_keys[stats->le_count++]=key;
                        unsigned old=stats->le_flags[k];
                        unsigned conn=fixed==10 ? (type==0 || type==1) : (type&1);
                        int rssi=(int8_t)e[fixed==10 ? off+size-1 : off+13];
                        unsigned flags=old|ad|(conn<<2);
                        if (rssi>=-70 && rssi<=20) flags|=128;
                        stats->le_flags[k]=(uint8_t)flags;
                        stats->le_names+=!!((flags^old)&1);
                        stats->le_visible+=!!((flags^old)&2);
                        stats->le_connect+=!!((flags^old)&4);
                        stats->le_ready+=((flags&7)==7 && (old&7)!=7);
                        stats->hid+=!!((flags^old)&8);
                        stats->audio+=!!((flags^old)&16);
                        stats->vendor+=!!((flags^old)&32);
                        stats->le_only+=!!((flags^old)&64);
                        stats->nearby+=!!((flags^old)&128);
                    }
                }
                unsigned bit=1u<<(h&31), slot=(h>>5)&7;
                if (!(stats->seen[slot]&bit)) stats->buckets++;
                stats->seen[slot]|=bit;
                off+=size;
            }
        }
        if (e[2] == 0x02) stats->le_reports += e[3];
        if (e[2] == 0x0d) stats->le_extended_reports += e[3];
    }
}

/* Stop each DMA chunk at a packet boundary. IBS bytes may never be inserted
 * into the middle of a command, ACL, SCO or ISO frame spanning several slots. */
static size_t tx_advance(struct qbt_tx_frame *f, const uint8_t *p, size_t n,
                         struct qbt_discovery_stats *stats) {
    size_t i=0;
    while(i<n) {
        if(!f->type) {
            uint8_t t=p[i++];if(t!=1 && t!=2 && t!=3 && t!=5)return 0;
            f->type=t;f->have=0;f->need=t==1||t==3?3:4;
        } else if(f->need) {
            f->header[f->have++]=p[i++];if(--f->need)continue;
            f->body=f->type==1||f->type==3?f->header[2]:
                (f->header[2]|(unsigned)f->header[3]<<8)&(f->type==5?0x3fff:0xffff);
            if (stats && f->type == 1) {
                int command = discovery_command(f->header[0] | (uint16_t)f->header[1] << 8);
                if (command >= 0) stats->sent[command]++;
            }
            if(!f->body){f->type=0;return i;}
        } else {
            size_t take=n-i;if(take>f->body)take=f->body;
            i+=take;f->body-=(unsigned)take;if(!f->body){f->type=0;return i;}
        }
    }
    return i;
}
static void event(struct qbt *q) {
    const uint8_t *e = q->event; unsigned n = q->event_length;
    trace_event(q, e, n);
    if (n >= 3 && e[0] == 0x10) { q->stats.hardware_errors++; q->stats.last_hardware_error = e[2]; }
    /* The speed change completes after the switch, at the new rate. */
    if (n >= 5 && e[0] == 0x0e && e[3] == 0x48 && e[4] == 0xfc) q->speed_reply = true;
    /* A nonzero TLV report describes an earlier segment; only status 0 answers a wait. */
    if (n >= 7 && e[0] == 0x0e && e[3] == 0x00 && e[4] == 0xfc && e[6] == 0x1e) {
        q->stats.tlv_acks++; q->stats.tlv_final_status = e[5];
        if (e[5]) return;
    }
    if (q->coex_swallow_opcode && n >= 5 && (e[0] == 0x0e || (e[0] == 0x0f && n >= 6))) {
        unsigned at = e[0] == 0x0e ? 3u : 4u;
        uint16_t op = (uint16_t)(e[at] | ((uint16_t)e[at + 1] << 8));
        if (op == q->coex_swallow_opcode) {
            q->stats.discovery.replay++;
            q->stats.discovery.last_rc=n>=6?e[e[0]==0x0e?5:2]:255;
            if(q->stats.discovery.last_rc) q->stats.discovery.rejected++;
            q->coex_swallow_opcode = 0;
            return;
        }
    }
    if (q->waiting && !q->complete) {
        bool match = false;
        if (!q->wait_event && n >= 5 && e[0] == 0x0e)
            match = (e[3] | (unsigned)e[4] << 8) == q->wait_opcode;
        else if (q->wait_event == e[0]) match = true;
        if (match) {
            /* Matching replies have independent storage from parser scratch. */
            memcpy(q->reply, e, n); q->reply_length = n; q->complete = true;
            return;
        }
        if (n >= 6 && e[0] == 0x0f && (e[4] | (unsigned)e[5] << 8) == q->wait_opcode && e[2]) {
            memcpy(q->reply, e, n); q->reply_length = n; q->complete = true;
            return;
        }
    }
    if (q->service && !q->drop) {
        discovery_event(&q->stats.discovery, e, n);
        if (n>=3 && e[0]==1) {
            if (q->stats.discovery.iq_start) {
                q->stats.discovery.iq_ms=(uint32_t)((now(q)-q->stats.discovery.iq_start)/1000000ULL);
                q->stats.discovery.iq_start=0;
            }
            if (q->inquiry_active) {
                bool was = q->wifi_coex || q->inquiry_active;
                q->inquiry_active = false;
                if (was && !q->wifi_coex) {
                    q->stats.discovery.coex = 0;
                    if (q->info.state == 2 && q->coex_saved_len >= 4u) {
                        memcpy(q->coex_pending, q->coex_saved_cmd, q->coex_saved_len);
                        q->coex_pending_len = q->coex_saved_len;
                        q->coex_phase = (q->le_scan_enabled && q->le_scan_enable_len >= 6u) ? 1u : 2u;
                        q->stats.coex_restores++;
                    }
                }
            }
        }
        q->forward[0] = 4; memcpy(q->forward + 1, e, n);
        q->forward_length = n + 1;
    } else q->stats.unmatched_events++;
}
struct qbt *qbt_create(const struct qbt_platform *p) {
    if (!p || !p->allocate || !p->release || !p->now_ns || !p->uart_write ||
        !p->uart_drained || !p->uart_speed || !p->uart_flow || !p->clock ||
        !p->pump || !p->wait_until || !p->receive || !p->firmware_get || !p->firmware_put) return NULL;
    struct qbt *q = p->allocate(p->context, sizeof(*q));
    if (q) { memset(q, 0, sizeof(*q)); q->ops = *p; q->clock_on = true; q->info.baud = 115200; }
    return q;
}
void qbt_destroy(struct qbt *q) {
    if (!q) return;
    struct qbt_platform p = q->ops; memset(q, 0, sizeof(*q)); p.release(p.context, q, sizeof(*q));
}
size_t qbt_receive(struct qbt *q, const uint8_t *data, size_t length) {
    if (q->info.state == 3) return 0;
    size_t i = 0;
    while (i < length) {
        if (!flush(q)) break;
        if (!q->header_need && !q->body) {
            uint8_t b = data[i++];
            if (b == WAKE_IND) {
                int e = clock_on(q);
                if (e) { qbt_fail(q, e); break; }
                q->rx_awake = true; control(q, WAKE_ACK); q->stats.wake_ack++;
            } else if (b == WAKE_ACK) {
                if (q->tx_state == QBT_WAKING) { q->tx_state = QBT_AWAKE; q->retry_at = 0; q->idle_at = now(q) + QBT_TX_IDLE; }
            } else if (b == SLEEP_IND) q->rx_awake = false;
            else if (b >= 2 && b <= 5) {
                q->type = b; q->header_length = 0; q->header_need = b == 4 ? 2 : b == 3 ? 3 : 4;
                q->drop = !q->service;
            } else { q->stats.malformed++; i = length; }
            continue;
        }
        if (q->header_need) {
            q->header[q->header_length++] = data[i++];
            if (--q->header_need) continue;
            uint8_t t = q->type;
            q->body = t == 4 ? q->header[1] : t == 3 ? q->header[2] :
                (q->header[2] | (unsigned)q->header[3] << 8) & (t == 5 ? 0x3fff : 0xffff);
            q->drop = q->drop || !q->service || (t == 2 &&
                (q->header[0] | (unsigned)q->header[1] << 8) == 0x2edc);
            if (t == 4) { memcpy(q->event, q->header, 2); q->event_length = 2; }
            else if (!q->drop) { q->forward[0] = t; memcpy(q->forward + 1, q->header, q->header_length); q->forward_length = q->header_length + 1; }
            if (!q->body && t == 4) event(q);
            continue;
        }
        size_t n = length - i;
        if (n > q->body) n = q->body;
        if (q->type == 4) {
            if (n > sizeof(q->event) - q->event_length) { q->stats.malformed++; break; }
            memcpy(q->event + q->event_length, data + i, n); q->event_length += (unsigned)n;
        } else if (!q->drop) {
            if (n > sizeof(q->forward)) n = sizeof(q->forward);
            memcpy(q->forward, data + i, n); q->forward_length = (unsigned)n;
        }
        i += n; q->body -= (unsigned)n;
        if (!q->body && q->type == 4) event(q);
    }
    q->stats.rx_bytes += i; (void)flush(q); return i;
}
/* 2.4 GHz BT/Wi-Fi coexistence clamp for LE Scan Parameters (0x200B) and
 * LE Extended Scan Parameters (0x2041). Operates on H4-stripped command bytes:
 * [op_lo, op_hi, plen, params...]. */
static bool clamp_le_scan_entry(uint8_t scan_type, uint8_t *interval_le, uint8_t *window_le, uint16_t max_interval) {
    uint16_t orig_int = (uint16_t)(interval_le[0] | ((uint16_t)interval_le[1] << 8));
    uint16_t orig_win = (uint16_t)(window_le[0] | ((uint16_t)window_le[1] << 8));
    uint16_t win = orig_win;
    uint16_t ivl = orig_int;

    /* Cap scan window to 10 ms (16 * 0.625 ms); keep HCI minimum 4 (2.5 ms) if nonzero. */
    if (win > 16u) win = 16u;
    if (win > 0u && win < 4u) win = 4u;

    /* Passive scan (type 0) <= 10% duty (interval >= 10 * window);
     * Active scan (type != 0) <= 20% duty (interval >= 5 * window). */
    uint32_t min_ivl = (scan_type == 0u) ? ((uint32_t)win * 10u) : ((uint32_t)win * 5u);
    if (min_ivl > max_interval) min_ivl = max_interval;
    if (ivl < min_ivl) ivl = (uint16_t)min_ivl;
    if (win > ivl) win = ivl;

    if (ivl == orig_int && win == orig_win) return false;
    interval_le[0] = (uint8_t)(ivl & 0xffu);
    interval_le[1] = (uint8_t)(ivl >> 8);
    window_le[0] = (uint8_t)(win & 0xffu);
    window_le[1] = (uint8_t)(win >> 8);
    return true;
}

bool qbt_coex_clamp_le_scan_cmd(uint8_t *cmd, size_t len, bool coex_active) {
    if (!coex_active || !cmd || len < 3u) return false;
    uint16_t op = (uint16_t)(cmd[0] | ((uint16_t)cmd[1] << 8));
    uint8_t plen = cmd[2];
    if (len != (size_t)plen + 3u) return false;

    if (op == 0x200bu) {
        /* HCI_LE_Set_Scan_Parameters: plen=7 -> type(1), interval(2), window(2), own(1), filter(1) */
        if (plen != 7u) return false;
        return clamp_le_scan_entry(cmd[3], cmd + 4, cmd + 6, 0x4000u);
    }
    if (op == 0x2041u) {
        /* HCI_LE_Set_Extended_Scan_Parameters: own(1), filter(1), phys(1), then 5 B per PHY bit (0x01=1M, 0x04=Coded) */
        if (plen < 3u) return false;
        uint8_t phys = cmd[5];
        if ((phys & ~0x05u) != 0u) return false;
        unsigned count = ((phys & 0x01u) ? 1u : 0u) + ((phys & 0x04u) ? 1u : 0u);
        if (plen != 3u + count * 5u) return false;
        bool changed = false;
        size_t off = 6u;
        for (unsigned i = 0; i < count; ++i, off += 5u) {
            if (clamp_le_scan_entry(cmd[off], cmd + off + 1u, cmd + off + 3u, 0xffffu))
                changed = true;
        }
        return changed;
    }
    return false;
}

static void tx_ring_push(struct qbt *q, const uint8_t *p, size_t n) {
    if (!n) return;
    unsigned tail = (q->tx_head + q->tx_length) % QBT_TX_CAPACITY;
    size_t first = QBT_TX_CAPACITY - tail;
    if (first > n) first = n;
    memcpy(q->tx + tail, p, first);
    if (n > first) memcpy(q->tx, p + first, n - first);
    q->tx_length += (unsigned)n;
}

/* First PHY, H4 included. Values are requested and queued, in 625 us units. */
static void scan_probe(struct qbt *q,const uint8_t *cmd,unsigned len) {
    unsigned off=cmd[1]==0x0b?4:7;
    if(len<off+5 || q->coex_saved_len<len) return;
    const uint8_t *a=q->coex_saved_cmd+off,*b=cmd+off;
    struct qbt_discovery_stats *d=&q->stats.discovery;
    d->opcode=cmd[1]; d->scan_type=a[0];
    d->interval=a[1]+256u*a[2]; d->window=a[3]+256u*a[4];
    d->out_interval=b[1]+256u*b[2]; d->out_window=b[3]+256u*b[4];
}

static bool scan_clamp_active(const struct qbt *q) {
    return q->wifi_coex || q->inquiry_active;
}

static void update_scan_clamp(struct qbt *q, bool was_active) {
    bool active = scan_clamp_active(q);
    if (active == was_active) return;
    q->stats.discovery.coex = active;
    if (!q->service || q->info.state != 2 || q->coex_saved_len < 4u) return;
    memcpy(q->coex_pending, q->coex_saved_cmd, q->coex_saved_len);
    q->coex_pending_len = q->coex_saved_len;
    if (active) {
        if (qbt_coex_clamp_le_scan_cmd(q->coex_pending + 1, q->coex_pending_len - 1u, true)) {
            q->stats.coex_clamps++;
            q->coex_phase = (q->le_scan_enabled && q->le_scan_enable_len >= 6u) ? 1u : 2u;
        } else {
            /* Already compliant; no need to re-send. */
            q->coex_pending_len = 0;
        }
    } else {
        q->stats.coex_restores++;
        q->coex_phase = (q->le_scan_enabled && q->le_scan_enable_len >= 6u) ? 1u : 2u;
    }
}

static void coex_finish_cmd(struct qbt *q) {
    if (q->in_cmd_len >= 4u && q->in_cmd[0] == 1u) {
        uint16_t op = (uint16_t)(q->in_cmd[1] | ((uint16_t)q->in_cmd[2] << 8));
        if (op==0x0419) q->stats.discovery.iq_req++;
        if(op==0x0401 && q->in_cmd_len==9) {
            q->stats.discovery.iq_start=now(q);
            q->stats.discovery.iq_le+=!!q->stats.discovery.enabled;
            const uint8_t *p=q->in_cmd+4;
            q->stats.discovery.lap=p[0]+256u*p[1]+65536u*p[2];
            q->stats.discovery.duration=p[3]; q->stats.discovery.limit=p[4];
            bool was = scan_clamp_active(q);
            q->inquiry_active = true;
            update_scan_clamp(q, was);
        }
        if (op==0x0c01 && q->in_cmd_len==12)
            q->stats.discovery.inquiry_mask=8u | !!(q->in_cmd[4]&2u) |
                (!!(q->in_cmd[8]&2u)<<1) | (!!(q->in_cmd[9]&64u)<<2);
        if (op==0x0c45 && q->in_cmd_len==5)
            q->stats.discovery.mode_plus_one=1u+q->in_cmd[4];
        if (op==0x0c05 && q->in_cmd_len>=5) {
            if (!q->in_cmd[4]) q->stats.discovery.inquiry_filter=0;
            if (q->in_cmd[4]==1 && q->in_cmd_len>=6)
                q->stats.discovery.inquiry_filter=q->in_cmd[5];
        }
        if(op==0x0402) {
            q->stats.discovery.cancel++;
            bool was = scan_clamp_active(q);
            q->inquiry_active = false;
            update_scan_clamp(q, was);
        }
        if (op == 0x200bu || op == 0x2041u) {
            memcpy(q->coex_saved_cmd, q->in_cmd, q->in_cmd_len);
            q->coex_saved_len = q->in_cmd_len;
            if (scan_clamp_active(q) && qbt_coex_clamp_le_scan_cmd(q->in_cmd + 1, q->in_cmd_len - 1u, true)) {
                q->stats.coex_clamps++;
            }
            scan_probe(q,q->in_cmd,q->in_cmd_len);
        } else if ((op==0x200c || op==0x2042) && q->in_cmd_len>=5) {
            q->stats.discovery.enabled=q->in_cmd[4];
            if (op == 0x2042u && q->in_cmd_len >= 10u) {
                if (q->in_cmd[4] == 1u && q->in_cmd[5] == 1u &&
                    !q->in_cmd[6] && !q->in_cmd[7] && !q->in_cmd[8] && !q->in_cmd[9]) {
                    /* Type-0 controller lacks Apple VSC duplicate-filter flush; disable
                     * continuous hardware duplicate filtering so late SCAN_RSP and
                     * newly-discoverable devices are never suppressed. */
                    q->in_cmd[5] = 0u;
                }
            } else if (op == 0x200cu && q->in_cmd_len == 6u && q->in_cmd[4] == 1u && q->in_cmd[5] == 1u) {
                q->in_cmd[5] = 0u;
            }
            q->le_scan_enabled = (q->in_cmd[4] != 0u);
            if (q->le_scan_enabled && q->in_cmd_len <= sizeof(q->le_scan_enable_cmd)) {
                memcpy(q->le_scan_enable_cmd, q->in_cmd, q->in_cmd_len);
                q->le_scan_enable_len = q->in_cmd_len;
            } else if (!q->le_scan_enabled) {
                q->le_scan_enable_len = 0;
                if (q->coex_phase == 3u) q->coex_phase = 0u;
            }
        }
    }
    tx_ring_push(q, q->in_cmd, q->in_cmd_len);
    q->in_cmd_len = 0;
}

int qbt_transmit(struct qbt *q, const uint8_t *p, size_t n) {
    if (!q->service || q->info.state != 2) return -ENETDOWN;
    if (!n || !p || n > QBT_TX_CAPACITY - q->tx_length - q->in_cmd_len) { q->stats.tx_rejected++; return -ENOBUFS; }
    size_t i = 0;
    while (i < n) {
        if (!q->in_frame.type) {
            uint8_t t = p[i++];
            if (t == 1u) {
                q->in_frame.type = 1u;
                q->in_frame.have = 0;
                q->in_frame.need = 3u;
                q->in_frame.body = 0;
                q->in_cmd[0] = 1u;
                q->in_cmd_len = 1u;
            } else if (t == 2u || t == 3u || t == 5u) {
                q->in_frame.type = t;
                q->in_frame.have = 0;
                q->in_frame.need = (t == 3u) ? 3u : 4u;
                q->in_frame.body = 0;
                tx_ring_push(q, &t, 1u);
            } else {
                /* Pass invalid H4 type byte through unchanged so qbt_step reports -EPROTO as before. */
                tx_ring_push(q, &t, 1u);
            }
        } else if (q->in_frame.type == 1u) {
            if (q->in_frame.need) {
                uint8_t b = p[i++];
                q->in_frame.header[q->in_frame.have++] = b;
                if (q->in_cmd_len < sizeof(q->in_cmd)) q->in_cmd[q->in_cmd_len++] = b;
                if (--q->in_frame.need == 0) {
                    q->in_frame.body = q->in_frame.header[2];
                    if (!q->in_frame.body) {
                        q->in_frame.type = 0;
                        coex_finish_cmd(q);
                    }
                }
            } else {
                size_t take = n - i;
                if (take > q->in_frame.body) take = q->in_frame.body;
                if (q->in_cmd_len + take <= sizeof(q->in_cmd)) {
                    memcpy(q->in_cmd + q->in_cmd_len, p + i, take);
                    q->in_cmd_len += (unsigned)take;
                }
                i += take;
                q->in_frame.body -= (unsigned)take;
                if (!q->in_frame.body) {
                    q->in_frame.type = 0;
                    coex_finish_cmd(q);
                }
            }
        } else {
            if (q->in_frame.need) {
                uint8_t b = p[i++];
                q->in_frame.header[q->in_frame.have++] = b;
                tx_ring_push(q, &b, 1u);
                if (--q->in_frame.need == 0) {
                    q->in_frame.body = (q->in_frame.type == 3u) ? q->in_frame.header[2] :
                        (q->in_frame.header[2] | ((unsigned)q->in_frame.header[3] << 8)) &
                        (q->in_frame.type == 5u ? 0x3fffu : 0xffffu);
                    if (!q->in_frame.body) q->in_frame.type = 0;
                }
            } else {
                size_t take = n - i;
                if (take > q->in_frame.body) take = q->in_frame.body;
                tx_ring_push(q, p + i, take);
                i += take;
                q->in_frame.body -= (unsigned)take;
                if (!q->in_frame.body) q->in_frame.type = 0;
            }
        }
    }
    q->stats.host_bytes += n;
    return 0;
}

void qbt_set_wifi_coex(struct qbt *q, bool active) {
    if (!q || q->wifi_coex == active) return;
    bool was = scan_clamp_active(q);
    q->wifi_coex = active;
    update_scan_clamp(q, was);
}

size_t qbt_transmit_capacity(const struct qbt *q) {
    return q->service && q->info.state==2?QBT_TX_CAPACITY-q->tx_length-q->in_cmd_len:0;
}
void qbt_step(struct qbt *q) {
    if (q->info.state == 3) return;
    (void)flush(q);
    if (q->coex_phase && !q->coex_swallow_opcode && !q->command_length && !q->tx_frame.type && q->service && q->info.state == 2) {
        if (q->coex_phase == 1u) {
            if (q->le_scan_enabled && q->le_scan_enable_len >= 6u) {
                uint16_t en_op = (uint16_t)(q->le_scan_enable_cmd[1] | ((uint16_t)q->le_scan_enable_cmd[2] << 8));
                memset(q->command, 0, q->le_scan_enable_len);
                q->command[0] = 1u;
                q->command[1] = q->le_scan_enable_cmd[1];
                q->command[2] = q->le_scan_enable_cmd[2];
                q->command[3] = q->le_scan_enable_cmd[3];
                q->command_length = q->le_scan_enable_len;
                q->command_offset = 0;
                q->coex_swallow_opcode = en_op;
            }
            q->coex_phase = 2u;
        } else if (q->coex_phase == 2u) {
            if (q->coex_pending_len) {
                scan_probe(q, q->coex_pending, q->coex_pending_len);
                memcpy(q->command, q->coex_pending, q->coex_pending_len);
                q->command_length = q->coex_pending_len;
                q->command_offset = 0;
                q->coex_swallow_opcode = (uint16_t)(q->coex_pending[1] | ((uint16_t)q->coex_pending[2] << 8));
                q->coex_pending_len = 0;
            }
            q->coex_phase = (q->le_scan_enabled && q->le_scan_enable_len >= 6u) ? 3u : 0u;
        } else if (q->coex_phase == 3u) {
            if (q->le_scan_enabled && q->le_scan_enable_len >= 6u) {
                memcpy(q->command, q->le_scan_enable_cmd, q->le_scan_enable_len);
                q->command_length = q->le_scan_enable_len;
                q->command_offset = 0;
                q->coex_swallow_opcode = (uint16_t)(q->le_scan_enable_cmd[1] | ((uint16_t)q->le_scan_enable_cmd[2] << 8));
            }
            q->coex_phase = 0u;
        }
    }
    uint64_t t = now(q); bool pending = q->command_length || (q->coex_phase && !q->coex_swallow_opcode) || (q->service && q->tx_length);
    /* A control byte needs the UART clock as much as a packet does. */
    if (pending || q->control_length) {
        int e = clock_on(q);
        if (e) { qbt_fail(q, e); return; }
    }
    if (q->ibs && pending && q->tx_state == QBT_ASLEEP) {
        q->tx_state = QBT_WAKING; q->wake_attempts = 1; control(q, WAKE_IND);
        q->retry_at = t + QBT_WAKE_RETRY; q->stats.wake_ind++;
    } else if (q->ibs && q->tx_state == QBT_WAKING && t >= q->retry_at) {
        if (++q->wake_attempts > 10) {
            q->info.error = -ETIMEDOUT; q->info.state = 3; q->service = false;
            q->retry_at = 0; q->stats.timeouts++; return;
        }
        control(q, WAKE_IND); q->retry_at = t + QBT_WAKE_RETRY; q->stats.wake_retries++;
    }
    if (q->control_length && q->clock_on && !q->tx_frame.type) {
        size_t n = uart_write(q, t, q->control, q->control_length);
        if (n > q->control_length) n = q->control_length;
        memmove(q->control, q->control + n, q->control_length - n); q->control_length -= (unsigned)n;
        if (q->control_length) return;
    }
    if (!q->ibs || q->tx_state == QBT_AWAKE) {
        const uint8_t *p = NULL; size_t n = 0; bool cmd = q->command_length != 0;
        if (cmd) { p = q->command + q->command_offset; n = q->command_length - q->command_offset; }
        else if (q->service && q->tx_length && !q->coex_phase) { p = q->tx + q->tx_head; n = QBT_TX_CAPACITY - q->tx_head; if (n > q->tx_length) n = q->tx_length; }
        if (n) {
            if (n > QBT_CHUNK) n = QBT_CHUNK;
            struct qbt_tx_frame preview=q->tx_frame;
            n=tx_advance(&preview,p,n,NULL);
            if(!n){q->info.error=-EPROTO;q->info.state=3;q->service=false;return;}
            size_t used = uart_write(q, t, p, n); if (used > n) used = n;
            if (used) trace_tx(q, p, used, q->tx_frame);
            if(used)(void)tx_advance(&q->tx_frame,p,used,cmd?NULL:&q->stats.discovery);
            q->stats.tx_bytes += used;
            if (cmd) { q->command_offset += (unsigned)used; if (q->command_offset == q->command_length) q->command_offset = q->command_length = 0; }
            else { q->tx_head = (q->tx_head + (unsigned)used) % QBT_TX_CAPACITY; q->tx_length -= (unsigned)used; }
            if (used) q->idle_at = t + QBT_TX_IDLE;
        }
        if (q->ibs && !q->command_length && !q->tx_length && !q->control_length &&
            !q->tx_frame.type && q->tx_state == QBT_AWAKE && q->idle_at && t >= q->idle_at && drained(q)) {
            control(q, SLEEP_IND); q->tx_state = QBT_ASLEEP; q->idle_at = 0; q->stats.sleep_ind++;
        }
    }
    if (q->ibs && q->tx_state == QBT_ASLEEP && !q->rx_awake && !q->tx_length &&
        !q->command_length && !q->control_length && !q->tx_frame.type && q->clock_on && drained(q)) {
        if (!q->ops.clock(q->ops.context, false)) {
            q->clock_on = false; q->stats.clock_sleeps++;
            /* The platform services the UART while it stops it and may hand over bytes through qbt_receive. A wake
             * indication among them leaves an acknowledgement to send and a peer that is awake: the clock goes back on. */
            if (q->info.state != 3 && (q->control_length || q->rx_awake)) {
                q->stats.clock_reverts++;
                int e = clock_on(q);
                if (e) qbt_fail(q, e);
            }
        }
    }
}
uint64_t qbt_deadline(const struct qbt *q) {
    if (q->info.state == 3) return UINT64_MAX;
    bool idle = q->ops.uart_drained(q->ops.context);
    /* Zero asks for another step at once, so it is given only while the UART takes bytes: after a refused write the
     * next attempt waits for write_retry_at. */
    if (q->control_length && !q->tx_frame.type && idle) return q->write_retry_at;
    if ((q->command_length || (q->coex_phase && !q->coex_swallow_opcode) || (q->service && q->tx_length)) && idle && q->tx_state != QBT_WAKING) return q->write_retry_at;
    if (q->tx_state == QBT_WAKING && q->retry_at) return q->retry_at;
    if (q->ibs && !q->tx_frame.type && q->tx_state == QBT_AWAKE && q->idle_at && idle) return q->idle_at;
    return UINT64_MAX;
}
void qbt_set_service(struct qbt *q, bool enabled) {
    q->service = enabled && q->info.state == 2;
    if (!q->service) {
        if(q->tx_frame.type){q->info.state=3;q->info.error=-ECANCELED;}
        q->drop = true;
        q->tx_head = q->tx_length = 0; q->forward_length = q->forward_offset = 0;
        memset(&q->in_frame, 0, sizeof(q->in_frame));
        q->in_cmd_len = 0;
        q->coex_saved_len = 0;
        q->coex_pending_len = 0;
        q->coex_swallow_opcode = 0;
        q->coex_phase = 0;
        q->le_scan_enabled = false;
        q->le_scan_enable_len = 0;
        q->inquiry_active = false;
    }
}
void qbt_rx_wake(struct qbt *q) {
    if (q->info.state == 3) return;
    int e = clock_on(q);
    if (e) qbt_fail(q, e);
}
void qbt_fail(struct qbt *q,int error) {
    q->info.state=3;q->info.error=error<0?error:-EIO;q->service=false;
    q->retry_at=q->idle_at=q->write_retry_at=0;
}
static int run(struct qbt *q, uint64_t deadline, unsigned predicate) {
    for (;;) {
        q->ops.pump(q->ops.context); qbt_step(q);
        if (q->info.error) return q->info.error;
        if ((predicate == 0 && !q->command_length) || (predicate == 1 && q->complete) ||
            (predicate == 2 && !q->command_length && drained(q))) return 0;
        uint64_t t = now(q); if (t >= deadline) { q->stats.timeouts++; return -ETIMEDOUT; }
        uint64_t next = qbt_deadline(q);
        /* Wire drain has no IRQ of its own: bytes waiting on it re-check here. */
        if (predicate == 2 || q->command_length || q->control_length) {
            if (!next || next > t + QBT_TX_POLL) next = t + QBT_TX_POLL;
        }
        if (!next || next > deadline) next = deadline;
        /* UART completion and ring-space producers signal this wait. */
        q->ops.wait_until(q->ops.context, next);
    }
}
int qbt_send_command(struct qbt *q, uint16_t op, const void *data, unsigned n) {
    if (n > 255 || (n && !data)) return -EINVAL;
    uint64_t deadline = now(q) + QBT_COMMAND_TIMEOUT;
    int e = run(q, deadline, 0); if (e) return e;
    q->command[0] = 1; q->command[1] = (uint8_t)op; q->command[2] = op >> 8; q->command[3] = (uint8_t)n;
    if (n) memcpy(q->command + 4, data, n);
    q->command_length = n + 4; q->command_offset = 0; q->stats.commands++;
    if (op == 0xfc00 && n && ((const uint8_t *)data)[0] == 0x1e) q->stats.tlv_sent++;
    return run(q, deadline, 0);
}
int qbt_command(struct qbt *q, uint16_t op, const void *data, unsigned n, uint8_t ev,
                uint8_t *reply, size_t *length) {
    if (q->waiting) return -EBUSY;
    q->wait_opcode = op; q->wait_event = ev; q->waiting = true; q->complete = false; q->reply_length = 0;
    uint64_t deadline = now(q) + QBT_COMMAND_TIMEOUT;
    int e = qbt_send_command(q, op, data, n);
    if (!e) e = run(q, deadline, 1);
    q->waiting = false;
    if (e) return e;
    unsigned skip = q->reply[0] == 0x0e ? 5 : 2;
    if (q->reply[0] == 0x0f) return -EIO;
    if (q->reply_length < skip || *length < q->reply_length - skip) return -EMSGSIZE;
    *length = q->reply_length - skip; memcpy(reply, q->reply + skip, *length); return 0;
}
int qbt_drain(struct qbt *q, uint64_t deadline) { return run(q, deadline, 2); }
void qbt_delay(struct qbt *q, unsigned ms) {
    uint64_t end = now(q) + (uint64_t)ms * 1000000;
    while (now(q) < end) { q->ops.pump(q->ops.context); qbt_step(q); q->ops.wait_until(q->ops.context, end); }
}
void qbt_get_info(const struct qbt *q, struct qbt_info *out) { *out = q->info; }
void qbt_get_stats(const struct qbt *q, struct qbt_stats *out) { *out = q->stats; }
void qbt_linux_log(struct qbt *q, int level, const char *format, ...) {
    if (!q->ops.log) return;
    char text[160]; va_list ap; va_start(ap, format); vsnprintf(text, sizeof(text), format, ap); va_end(ap);
    q->ops.log(q->ops.context, level, text);
}
