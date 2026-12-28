/* Tests for ack_thin.c (tools/engine-patches.sh section 19). */
#include "ack_thin.c"

#include <stdio.h>
#include <stdlib.h>

static int sent;
static uint8_t last[1500];

static void
emit(void *ctx, const uint8_t *p, size_t len)
{
    (void)ctx;
    memcpy(last, p, len);
    sent++;
}

#define CHECK(x) \
    do { \
        if (!(x)) { \
            printf("FAIL line %d: %s\n", __LINE__, #x); \
            exit(1); \
        } \
    } while (0)

/* An IPv4 or IPv6 TCP packet; opts: 0 none, 1 timestamp, 2 SACK. */
static size_t
tcp(uint8_t *p, int v, uint8_t port, uint32_t ack, uint8_t flags, int opts, size_t data)
{
    size_t ihl = v == 4 ? 20 : 40, thl = opts ? 32 : 20, len = ihl + thl + data;
    memset(p, 0, len);
    if (v == 4) {
        p[0] = 0x45, p[2] = (uint8_t)(len >> 8), p[3] = (uint8_t)len, p[6] = 0x40, p[9] = 6;
    } else {
        p[0] = 0x60, p[4] = (uint8_t)((len - 40) >> 8), p[5] = (uint8_t)(len - 40), p[6] = 6;
    }
    uint8_t *t = p + ihl;
    t[1] = port, t[12] = (uint8_t)(thl / 4 << 4), t[13] = flags;
    for (int i = 0; i < 4; i++) t[8 + i] = (uint8_t)(ack >> (24 - 8 * i));
    if (opts) t[20] = t[21] = 1, t[22] = opts == 1 ? 8 : 5, t[23] = 10;
    return len;
}

static uint32_t
last_ack(int v)
{
    return bt_ack_be32(last + (v == 4 ? 20 : 40) + 8);
}

int
main(void)
{
    static bt_ack_thin_t q;
    uint8_t p[1500];
    const uint64_t gap = 10000;
    uint64_t t = 1000000;

    for (int v = 4; v <= 6; v += 2) {
        for (int o = 0; o <= 1; o++) {
            memset(&q, 0, sizeof(q)), sent = 0, t += 1000000;
#define OFFER(port, ack, flags, opts, data) \
    bt_ack_offer(&q, p, tcp(p, v, port, ack, flags, opts, data), t, gap, emit, NULL)
            /* the first goes at once, the next are held, the newest leaves on time */
            CHECK(OFFER(1, 100, 0x10, o, 0) == 0);
            CHECK(bt_ack_next(&q) == UINT64_MAX);
            t += 1000;
            CHECK(OFFER(1, 200, 0x10, o, 0) == 1);
            CHECK(OFFER(1, 300, 0x10, o, 0) == 1);
            CHECK(bt_ack_next(&q) == t + 9000);
            bt_ack_tick(&q, t + 8999, emit, NULL);
            CHECK(sent == 0);
            t += 9000;
            bt_ack_tick(&q, t, emit, NULL);
            CHECK(sent == 1 && last_ack(v) == 300 && q.n_held == 0);
            /* due but not yet ticked: the newer one goes in its place */
            CHECK(OFFER(1, 400, 0x10, o, 0) == 1);
            t += gap;
            CHECK(OFFER(1, 500, 0x10, o, 0) == 0);
            CHECK(sent == 1 && q.n_held == 0);
            /* a repeat (a loss) goes at once, after the held one */
            CHECK(OFFER(1, 600, 0x10, o, 0) == 1);
            CHECK(OFFER(1, 600, 0x10, o, 0) == 0);
            CHECK(sent == 2 && last_ack(v) == 600);
            /* so do SACK, data, FIN and RST */
            const struct { uint8_t flags; int opts; size_t data; } now[] = {
                {0x10, 2, 0}, {0x18, o, 50}, {0x11, o, 0}, {0x14, o, 0}};
            uint32_t a = 700;
            for (int i = 0; i < 4; i++, a += 100) {
                int before = sent;
                t += gap;
                CHECK(OFFER(1, a, 0x10, o, 0) == 0);
                CHECK(OFFER(1, a + 10, 0x10, o, 0) == 1);
                CHECK(OFFER(1, a + 20, now[i].flags, now[i].opts, now[i].data) == 0);
                CHECK(sent == before + 1 && last_ack(v) == a + 10 && q.n_held == 0);
            }
            /* sequence numbers wrap */
            t += gap;
            CHECK(OFFER(1, 0xfffffff0u, 0x10, o, 0) == 0);
            CHECK(OFFER(1, 0xfffffff8u, 0x10, o, 0) == 1);
            CHECK(OFFER(1, 8, 0x10, o, 0) == 1);
            bt_ack_tick(&q, t + gap, emit, NULL);
            CHECK(last_ack(v) == 8);
        }
    }

    /* no gap known: nothing is held */
    memset(&q, 0, sizeof(q));
    for (uint32_t a = 1; a < 50; a++) {
        CHECK(bt_ack_offer(&q, p, tcp(p, 4, 1, a, 0x10, 1, 0), t, 0, emit, NULL) == 0);
    }
    /* UDP, fragments and short packets pass */
    size_t n = tcp(p, 4, 1, 60, 0x10, 0, 0);
    p[9] = 17;
    CHECK(bt_ack_offer(&q, p, n, t, gap, emit, NULL) == 0);
    p[9] = 6, p[6] = 0x20;
    CHECK(bt_ack_offer(&q, p, n, t, gap, emit, NULL) == 0);
    CHECK(bt_ack_offer(&q, p, 10, t, gap, emit, NULL) == 0);

    /* many flows, some on one slot: every flow's newest ACK gets out */
    memset(&q, 0, sizeof(q));
    uint32_t got[256] = {0};
    for (uint32_t a = 1; a <= 20; a++) {
        t += 100;
        for (int f = 0; f < 256; f++) {
            n = tcp(p, 4, (uint8_t)f, a, 0x10, 1, 0);
            uint8_t mine[100];
            memcpy(mine, p, n);
            sent = 0;
            int kept = bt_ack_offer(&q, mine, n, t, gap, emit, NULL);
            if (sent) got[last[21]] = last_ack(4);
            if (!kept) got[f] = a;
        }
    }
    for (int i = 0; i < BT_ACK_FLOWS; i++) {
        if (!q.f[i].held_len) continue;
        got[q.f[i].held[21]] = bt_ack_be32(q.f[i].held + 28);
    }
    for (int f = 0; f < 256; f++) CHECK(got[f] == 20);
    puts("ack_thin: ok");
    return 0;
}
