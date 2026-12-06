/* Bondtun (tools/engine-patches.sh): the upload limit and follow-%, one
 * budget for every packet the phone sends that counts in flight, on any
 * line. Pasted at the end of xquic's xqc_pacing.c; xqc_send_ctl.c asks it
 * before a packet goes out (a short budget arms that line's pacing timer, so
 * the packet waits in xquic's queue and apps wait for room) and tells it what
 * the server confirmed. Process-wide: a phone runs one connection, and
 * everything is off until set. tools/engine/send_governor_test.c builds it
 * alone with a fake clock.
 *
 *   upload limit  the most bytes a second; 0 = none.
 *   follow-%      the most is that percent of what the server confirmed
 *                 lately (the best 100 ms of the window), at least 1 Mbit/s;
 *                 with nothing confirmed in the window (start, or idle) it
 *                 is that percent of the start rate. 0 = off.
 *   burst         what may go at once before the budget paces it: small
 *                 transfers go out immediately. */

#ifndef XQC_EXPORT_PUBLIC_API
#  define XQC_EXPORT_PUBLIC_API
#endif

#define BT_GOV_BIN_US 100000u   /* one bin: 100 ms of confirmed bytes */
#define BT_GOV_MAX_BINS 100     /* a window of at most 10 s */
#define BT_GOV_FLOOR 125000u    /* follow never asks for less than 1 Mbit/s */

static struct {
    uint64_t limit;   /* bytes a second; 0 = none */
    uint32_t follow;  /* percent; 0 = off */
    int nbins;        /* the window, in bins */
    uint64_t start;   /* bytes a second when nothing was confirmed lately */
    uint32_t burst;   /* bytes that may go at once */
    double tokens;
    xqc_usec_t last;  /* last refill; 0 = the budget starts full */
    uint64_t bins[BT_GOV_MAX_BINS];
    int cur;
    xqc_usec_t bin0;  /* start of the current bin */
} bt_gov = {0, 0, 10, 1250000, 64 * 1024, 0, 0, {0}, 0, 0};

/* Moves the bins along to now; skipped bins confirmed nothing. */
static void
bt_gov_roll(xqc_usec_t now)
{
    if (now < bt_gov.bin0) return;
    uint64_t k = (now - bt_gov.bin0) / BT_GOV_BIN_US;
    if (k == 0) return;
    if (k >= BT_GOV_MAX_BINS) {
        memset(bt_gov.bins, 0, sizeof bt_gov.bins);
        bt_gov.cur = 0;
    } else {
        for (uint64_t i = 0; i < k; i++) {
            bt_gov.cur = (bt_gov.cur + 1) % BT_GOV_MAX_BINS;
            bt_gov.bins[bt_gov.cur] = 0;
        }
    }
    bt_gov.bin0 += k * BT_GOV_BIN_US;
}

/* What the server confirmed lately, bytes a second: the best finished bin
 * of the window. */
uint64_t xqc_bondtun_gov_delivered(xqc_usec_t now);
uint64_t
xqc_bondtun_gov_delivered(xqc_usec_t now)
{
    uint64_t best = 0;
    bt_gov_roll(now);
    for (int i = 1; i <= bt_gov.nbins; i++) {
        uint64_t b = bt_gov.bins[(bt_gov.cur - i + BT_GOV_MAX_BINS) % BT_GOV_MAX_BINS];
        if (b > best) best = b;
    }
    return best * (1000000u / BT_GOV_BIN_US);
}

/* The most bytes a second right now; 0 = no budget at all. */
uint64_t xqc_bondtun_gov_rate(xqc_usec_t now);
uint64_t
xqc_bondtun_gov_rate(xqc_usec_t now)
{
    uint64_t rate = UINT64_MAX;
    if (!bt_gov.limit && !bt_gov.follow) return 0;
    if (bt_gov.follow) {
        uint64_t d = xqc_bondtun_gov_delivered(now);
        uint64_t base = d ? (d > BT_GOV_FLOOR ? d : BT_GOV_FLOOR) : bt_gov.start;
        uint64_t f = base / 100 * bt_gov.follow + base % 100 * bt_gov.follow / 100;
        if (f < rate) rate = f;
    }
    if (bt_gov.limit && bt_gov.limit < rate) rate = bt_gov.limit;
    return rate ? rate : 1;
}

static double
bt_gov_refill(xqc_usec_t now, uint64_t rate)
{
    double depth = (double)rate * 0.002; /* at least 2 ms of the rate */
    if (depth < bt_gov.burst) depth = bt_gov.burst;
    if (bt_gov.last == 0) {
        bt_gov.tokens = depth;
        bt_gov.last = now;
    } else if (now > bt_gov.last) { /* times from just before the last one add nothing */
        bt_gov.tokens += (double)(now - bt_gov.last) * (double)rate / 1e6;
        bt_gov.last = now;
    }
    if (bt_gov.tokens > depth) bt_gov.tokens = depth;
    return depth;
}

/* 1: bytes may go now. 0: wait *delay_us (at least 1 ms) first. */
int xqc_bondtun_gov_allows(uint32_t bytes, xqc_usec_t now, uint64_t *delay_us);
int
xqc_bondtun_gov_allows(uint32_t bytes, xqc_usec_t now, uint64_t *delay_us)
{
    uint64_t rate = xqc_bondtun_gov_rate(now);
    if (rate == 0) return 1;
    bt_gov_refill(now, rate);
    if (bt_gov.tokens >= (double)bytes) return 1;
    uint64_t d = (uint64_t)(((double)bytes - bt_gov.tokens) * 1e6 / (double)rate) + 1;
    *delay_us = d < 1000 ? 1000 : d;
    return 0;
}

void xqc_bondtun_gov_on_sent(uint32_t bytes, xqc_usec_t now);
void
xqc_bondtun_gov_on_sent(uint32_t bytes, xqc_usec_t now)
{
    uint64_t rate = xqc_bondtun_gov_rate(now);
    if (rate == 0) return;
    double depth = bt_gov_refill(now, rate);
    bt_gov.tokens -= bytes;
    if (bt_gov.tokens < -depth) bt_gov.tokens = -depth;
}

/* Bytes the server confirmed for the first time (repeats not counted). */
void xqc_bondtun_gov_on_acked(uint32_t bytes, xqc_usec_t now);
void
xqc_bondtun_gov_on_acked(uint32_t bytes, xqc_usec_t now)
{
    bt_gov_roll(now);
    bt_gov.bins[bt_gov.cur] += bytes;
}

/* Back to nothing confirmed and a full budget (a new connection). */
XQC_EXPORT_PUBLIC_API void xqc_bondtun_gov_forget(void);
XQC_EXPORT_PUBLIC_API void
xqc_bondtun_gov_forget(void)
{
    memset(bt_gov.bins, 0, sizeof bt_gov.bins);
    bt_gov.cur = 0;
    bt_gov.bin0 = 0;
    bt_gov.tokens = 0;
    bt_gov.last = 0;
}

/* The settings; each takes effect on the next packet. */
XQC_EXPORT_PUBLIC_API void xqc_bondtun_set_upload_limit(uint64_t bits_per_sec);
XQC_EXPORT_PUBLIC_API void
xqc_bondtun_set_upload_limit(uint64_t bits_per_sec)
{
    bt_gov.limit = bits_per_sec / 8;
}

XQC_EXPORT_PUBLIC_API void xqc_bondtun_set_follow(uint32_t percent, uint32_t window_ms,
                                                  uint64_t start_bits_per_sec);
XQC_EXPORT_PUBLIC_API void
xqc_bondtun_set_follow(uint32_t percent, uint32_t window_ms, uint64_t start_bits_per_sec)
{
    int n = (int)(window_ms / (BT_GOV_BIN_US / 1000));
    bt_gov.follow = percent;
    bt_gov.nbins = n < 1 ? 1 : n > BT_GOV_MAX_BINS ? BT_GOV_MAX_BINS : n;
    bt_gov.start = start_bits_per_sec / 8 ? start_bits_per_sec / 8 : 1;
}

XQC_EXPORT_PUBLIC_API void xqc_bondtun_set_upload_burst(uint32_t bytes);
XQC_EXPORT_PUBLIC_API void
xqc_bondtun_set_upload_burst(uint32_t bytes)
{
    bt_gov.burst = bytes < 1500 ? 1500 : bytes;
}

/* The budget now and what the server confirmed lately, in bits a second. */
XQC_EXPORT_PUBLIC_API void xqc_bondtun_governor_stats(uint64_t *rate_bps, uint64_t *delivered_bps);
XQC_EXPORT_PUBLIC_API void
xqc_bondtun_governor_stats(uint64_t *rate_bps, uint64_t *delivered_bps)
{
    xqc_usec_t now = xqc_monotonic_timestamp();
    if (rate_bps) *rate_bps = xqc_bondtun_gov_rate(now) * 8;
    if (delivered_bps) *delivered_bps = xqc_bondtun_gov_delivered(now) * 8;
}
