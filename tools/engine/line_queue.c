/* Bondtun (tools/engine-patches.sh section 23): how much may wait on one line.
 * A carrier or a router keeps a second or more of what a phone sends rather
 * than drop it, and everything on that line then waits behind it: calls,
 * confirmations for downloads, the connections that stay on the line. BBR2
 * fills that queue when a line's speed changes, and its delay compensation
 * takes the waiting for a longer line and adds even more.
 * Here a line whose answers take longer than its own lowest delay plus
 * max-queue-ms gets no more in flight than what it passed on lately covers in
 * that time, so the queue drains and the data goes to a line with room. A line
 * without a queue is never held back.
 * That works on a queue of its own making. When something else fills the line
 * (a hotspot device without Bondtun, another phone on the same tower), holding
 * back drains nothing: the other sender takes the room, and the limit, which
 * follows what gets through, would shrink to almost nothing. So when the delay
 * is still there after BT_QUEUE_TRY_US of holding back, and the line passes on
 * less than half of what it did, it sends as BBR2 would for BT_QUEUE_FREE_US,
 * then tries again, each time after twice as long. Next to a steady stream (a
 * video call) it keeps its share while holding back, and goes on doing so.
 * A phone's sending only ([BBR2] max-queue-ms, 0 off); a server's is as it was.
 * Pasted into xqc_bbr2.c; tools/engine/line_queue_test.c. */
static uint32_t xqc_bbr2_max_queue_us = 100000;

/* The lowest delay is of the last 30 to 60 s, so a line whose delay changed for
 * good gets a new one. */
#define BT_QUEUE_LOW_US (30ULL * 1000000)
/* What it passed on lately: the best of the last three stretches this long. */
#define BT_QUEUE_RATE_US (200ULL * 1000)

/* A second and two round trips are enough for a queue of its own to drain. */
#define BT_QUEUE_TRY_US (1000ULL * 1000)
#define BT_QUEUE_FREE_US (10ULL * 1000000)
#define BT_QUEUE_FREE_MOST_US (40ULL * 1000000)

static bool
bt_queue_limited(xqc_sample_t *sampler)
{
    return xqc_bbr2_max_queue_us > 0 && sampler->send_ctl->ctl_conn->conn_type == XQC_CONN_TYPE_CLIENT;
}

static void
bt_queue_limit(xqc_bbr2_t *bbr2, xqc_sample_t *sampler)
{
    bt_line_queue_t *q = &bbr2->bt_queue;
    uint64_t now = sampler->now, rtt = sampler->send_ctl->ctl_latest_rtt;
    if (rtt == 0) {
        return;
    }
    if (q->low_us == 0 || now >= q->low_us + BT_QUEUE_LOW_US) {
        q->low[0] = q->low_us == 0 ? rtt : q->low[1];
        q->low[1] = rtt;
        q->low_us = now;
    }
    q->low[1] = xqc_min(q->low[1], rtt);

    if (q->rate_us == 0) {
        q->rate_us = now;
    } else {
        q->acked += sampler->acked;
    }
    if (now >= q->rate_us + BT_QUEUE_RATE_US) {
        q->rate[2] = q->rate[1];
        q->rate[1] = q->rate[0];
        q->rate[0] = q->acked * 1000000 / (now - q->rate_us);
        q->rate_us = now;
        q->acked = 0;
        q->usual -= q->usual / 128; /* half of it goes in 18 s */
    }

    uint64_t most_us = xqc_min(q->low[0], q->low[1]) + xqc_bbr2_max_queue_us;
    uint64_t rate = xqc_max(q->rate[0], xqc_max(q->rate[1], q->rate[2]));
    q->usual = xqc_max(q->usual, rate);
    if (!bt_queue_limited(sampler) || rate == 0) {
        return;
    }
    if (rtt <= most_us) {
        /* no queue; for good once it stays that way */
        if (q->clear_us == 0) {
            q->clear_us = now;
        } else if (now >= q->clear_us + BT_QUEUE_TRY_US) {
            q->free_for_us = 0;
        }
        q->held_us = 0;
        return;
    }
    q->clear_us = 0;
    if (now < q->free_until_us) {
        return;
    }
    if (q->held_us == 0) {
        q->held_us = now;
        q->held_rtt = rtt;
    } else if (now >= q->held_us + BT_QUEUE_TRY_US + 2 * q->held_rtt && rate < q->usual / 2) {
        q->free_for_us = q->free_for_us ? xqc_min(2 * q->free_for_us, BT_QUEUE_FREE_MOST_US) : BT_QUEUE_FREE_US;
        q->free_until_us = now + q->free_for_us;
        q->held_us = 0;
        return;
    }
    uint64_t most = xqc_max(rate * most_us / 1000000, 2 * (uint64_t)xqc_bbr2_min_cwnd);
    if (bbr2->congestion_window > most) {
        bbr2->congestion_window = (uint32_t)most;
    }
}

