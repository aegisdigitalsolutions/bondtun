/* Bondtun (tools/engine-patches.sh 19): fewer TCP confirmations on a weak
 * uplink. Pure logic, no engine calls; the caller sends what it is handed.
 *
 * A phone confirms a download with a small packet (a pure ACK) for about every
 * second packet it gets. Outside the tunnel a modem can drop the ones a later
 * one replaces; inside it they are encrypted, so each goes out as a full
 * tunnel packet and a weak uplink fills with them. An ACK says "everything up
 * to here", so only the newest matters: each connection sends at most one per
 * `gap` (a quarter of a round trip), and a held one always goes out when the
 * gap ends. Anything else, an ACK reporting a loss (SACK or a repeat) or a
 * packet with data, is never held, and what is held goes out before it. */
#ifndef BONDTUN_ACK_THIN_C
#define BONDTUN_ACK_THIN_C
#include <stdint.h>
#include <string.h>

#define BT_ACK_FLOWS 256 /* a power of two; two flows on one slot just hold less */
#define BT_ACK_MAX   100 /* IPv6 + TCP with every option */

typedef struct {
    uint8_t key[37]; /* version, addresses, ports */
    uint8_t held[BT_ACK_MAX];
    size_t held_len;    /* 0: none held */
    uint64_t sent_us;   /* when this flow's last pure ACK went out */
    uint64_t due_us;    /* when the held one goes out */
} bt_ack_flow_t;

typedef struct {
    bt_ack_flow_t f[BT_ACK_FLOWS];
    int n_held;
} bt_ack_thin_t;

typedef void (*bt_ack_emit_fn)(void *ctx, const uint8_t *pkt, size_t len);

static uint32_t
bt_ack_be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

/* The flow of an unfragmented TCP packet: fills key and returns where its TCP
 * header starts, 0 when it is something else. */
static size_t
bt_ack_flow_key(const uint8_t *p, size_t len, uint8_t key[37])
{
    size_t ihl, alen;
    const uint8_t *addr;
    if (len < 40) return 0;
    if (p[0] >> 4 == 4) {
        ihl = (size_t)(p[0] & 15) * 4;
        if (ihl < 20 || p[9] != 6 || (p[6] & 0x3f) || p[7]) return 0;
        addr = p + 12;
        alen = 8;
    } else if (p[0] >> 4 == 6) {
        ihl = 40;
        if (p[6] != 6) return 0;
        addr = p + 8;
        alen = 32;
    } else {
        return 0;
    }
    if (len < ihl + 20) return 0;
    memset(key, 0, 37);
    key[0] = p[0] >> 4;
    memcpy(key + 1, addr, alen);
    memcpy(key + 33, p + ihl, 4);
    return ihl;
}

/* A pure ACK that may be held: no data, only the ACK flag, and no option but a
 * timestamp (so no SACK). */
static int
bt_ack_plain(const uint8_t *p, size_t len, size_t ihl)
{
    static const uint8_t ts[4] = {1, 1, 8, 10};
    const uint8_t *t = p + ihl;
    size_t thl = (size_t)(t[12] >> 4) * 4;
    size_t total = p[0] >> 4 == 4 ? (size_t)p[2] << 8 | p[3]
                                  : ((size_t)p[4] << 8 | p[5]) + 40;
    if (len > BT_ACK_MAX || total != len || t[13] != 0x10) return 0;
    if (thl == 20) return len == ihl + 20;
    return thl == 32 && len == ihl + 32 && memcmp(t + 20, ts, 4) == 0;
}

static void
bt_ack_emit(bt_ack_thin_t *q, bt_ack_flow_t *f, uint64_t now, bt_ack_emit_fn emit, void *ctx)
{
    uint8_t pkt[BT_ACK_MAX];
    size_t n = f->held_len;
    if (!n) return;
    memcpy(pkt, f->held, n);
    f->held_len = 0;
    f->sent_us = now;
    q->n_held--;
    emit(ctx, pkt, n);
}

/* Offer a packet about to be sent. 1: kept here, the caller is done with it.
 * 0: the caller sends it now (after anything emitted meanwhile). */
static int
bt_ack_offer(bt_ack_thin_t *q, const uint8_t *p, size_t len, uint64_t now, uint64_t gap,
             bt_ack_emit_fn emit, void *ctx)
{
    uint8_t key[37];
    size_t ihl = bt_ack_flow_key(p, len, key);
    if (!ihl) return 0;
    uint32_t h = 2166136261u;
    for (int i = 0; i < 37; i++) h = (h ^ key[i]) * 16777619u;
    bt_ack_flow_t *f = &q->f[(h ^ h >> 16) & (BT_ACK_FLOWS - 1)];
    int plain = bt_ack_plain(p, len, ihl);
    if (memcmp(f->key, key, 37) != 0) {
        if (!plain) return 0; /* nothing of this flow is held */
        bt_ack_emit(q, f, now, emit, ctx);
        memcpy(f->key, key, 37);
        f->sent_us = 0;
    }
    if (plain && f->held_len) {
        size_t hh = f->held[0] >> 4 == 4 ? (size_t)(f->held[0] & 15) * 4 : 40;
        const uint8_t *a = f->held + hh, *b = p + ihl;
        int32_t step = (int32_t)(bt_ack_be32(b + 8) - bt_ack_be32(a + 8));
        if (step > 0 && memcmp(a + 4, b + 4, 4) == 0) {
            if (now >= f->due_us) { /* the newer one goes in its place */
                f->held_len = 0;
                q->n_held--;
                f->sent_us = now;
                return 0;
            }
            memcpy(f->held, p, len);
            f->held_len = len;
            return 1;
        }
        plain = 0; /* a repeat or a window update */
    }
    if (!plain || now >= f->sent_us + gap) {
        bt_ack_emit(q, f, now, emit, ctx);
        if (plain) f->sent_us = now;
        return 0;
    }
    memcpy(f->held, p, len);
    f->held_len = len;
    f->due_us = f->sent_us + gap;
    q->n_held++;
    return 1;
}

/* Send what is due. */
static void
bt_ack_tick(bt_ack_thin_t *q, uint64_t now, bt_ack_emit_fn emit, void *ctx)
{
    for (int i = 0; q->n_held && i < BT_ACK_FLOWS; i++)
        if (q->f[i].held_len && now >= q->f[i].due_us) bt_ack_emit(q, &q->f[i], now, emit, ctx);
}

/* When the next held one is due; UINT64_MAX when none is held. */
static uint64_t
bt_ack_next(const bt_ack_thin_t *q)
{
    uint64_t t = UINT64_MAX;
    for (int i = 0; q->n_held && i < BT_ACK_FLOWS; i++)
        if (q->f[i].held_len && q->f[i].due_us < t) t = q->f[i].due_us;
    return t;
}
#endif
