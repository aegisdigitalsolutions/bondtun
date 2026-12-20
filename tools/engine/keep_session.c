/* Bondtun (tools/engine-patches.sh 11): when a phone gives up on its
 * connection to the server.
 *
 * Stock, both sides drop a silent connection after the QUIC idle timeout,
 * and the timeout is the smaller of the two sides'. A phone with dead-after
 * set used to advertise its dead-after (20 s) there, so the server dropped
 * the session after 20 s of silence too, and an iPhone that slept longer
 * than that (iOS stops the keepalive PINGs while it sleeps) had to make a
 * whole new connection on every wake: the VPN icon flashed and every line
 * started over.
 *
 * Now both sides advertise a long idle timeout (the server holds a phone's
 * session through sleep) and the phone keeps its own fast rule here:
 *   - awake, nothing received for dead-after: the connection is dead (an IP
 *     change, a dead server): close it and reconnect, as before;
 *   - back from a sleep of dead-after or more: send a PING at once; anything
 *     received within the probe window means the session lived through the
 *     sleep and nothing restarts; nothing means it didn't: reconnect now.
 * Sleep is seen as a gap between ticks (the clock keeps counting while the
 * phone sleeps: mach_continuous_time on iOS). Awake, the engine ticks at
 * least every keepalive (15 s), always under dead-after. */
#include <stdint.h>

#define BT_KEEP_NOTHING 0
#define BT_KEEP_PING 1  /* back from sleep: send a PING now */
#define BT_KEEP_CLOSE 2 /* the connection is dead: close it, reconnect */

typedef struct {
    const void *conn;      /* the connection this is about; a new one starts over */
    uint64_t last_tick_us; /* 0: not started */
    uint64_t silent_us;    /* awake time with nothing received */
    uint64_t probe_end_us; /* 0: no wake probe running */
    uint32_t last_recv;    /* the connection's received-packet count */
} bt_keep_t;

static void
bt_keep_start(bt_keep_t *k, const void *conn, uint64_t now_us, uint32_t recv)
{
    k->conn = conn;
    k->last_tick_us = now_us;
    k->silent_us = 0;
    k->probe_end_us = 0;
    k->last_recv = recv;
}

/* One look, on every tick of an established connection. */
static int
bt_keep_tick(bt_keep_t *k, const void *conn, uint64_t now_us, uint32_t recv,
             uint64_t dead_us, uint64_t probe_us)
{
    if (k->conn != conn || k->last_tick_us == 0 || now_us < k->last_tick_us) {
        bt_keep_start(k, conn, now_us, recv);
        return BT_KEEP_NOTHING;
    }
    uint64_t gap = now_us - k->last_tick_us;
    k->last_tick_us = now_us;
    if (recv != k->last_recv) { /* the server answered: alive */
        k->last_recv = recv;
        k->silent_us = 0;
        k->probe_end_us = 0;
        return BT_KEEP_NOTHING;
    }
    if (gap >= dead_us) { /* slept: ask the server at once */
        k->silent_us = 0;
        k->probe_end_us = now_us + probe_us;
        return BT_KEEP_PING;
    }
    if (k->probe_end_us) return now_us >= k->probe_end_us ? BT_KEEP_CLOSE : BT_KEEP_NOTHING;
    k->silent_us += gap; /* under dead-after: counted like stock's idle timer */
    return k->silent_us >= dead_us ? BT_KEEP_CLOSE : BT_KEEP_NOTHING;
}
