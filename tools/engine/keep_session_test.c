/* Tests for keep_session.c (when a phone gives up on its connection), built
 * alone: cc -std=c11 -Wall -Wextra -Werror. */
#include <stdio.h>
#include "keep_session.c"

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

#define S 1000000ULL
static const uint64_t DEAD = 20 * S, PROBE = 3 * S;
static int conn_a, conn_b;

int
main(void)
{
    bt_keep_t k = {0};
    uint64_t t = 100 * S;
    uint32_t recv = 10;

    /* Awake and answered: never closes. */
    CHECK(bt_keep_tick(&k, &conn_a, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "start");
    for (int i = 0; i < 100; i++) {
        t += 15 * S;
        recv += 1; /* the keepalive's ACK */
        CHECK(bt_keep_tick(&k, &conn_a, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "alive %d", i);
    }

    /* Awake, the server goes silent (IP change): closed after dead-after. */
    int r = BT_KEEP_NOTHING;
    uint64_t silent_from = t;
    while (r == BT_KEEP_NOTHING && t - silent_from < 60 * S) {
        t += 1 * S;
        r = bt_keep_tick(&k, &conn_a, t, recv, DEAD, PROBE);
    }
    CHECK(r == BT_KEEP_CLOSE && t - silent_from == DEAD, "dead after 20 s awake: %d at %llu s", r,
          (unsigned long long)((t - silent_from) / S));

    /* A new connection starts over. */
    CHECK(bt_keep_tick(&k, &conn_b, t, 0, DEAD, PROBE) == BT_KEEP_NOTHING, "new conn");

    /* Slept 10 minutes, the session lived: one PING, answered, nothing restarts. */
    recv = 0;
    t += 600 * S;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_PING, "wake: ping");
    t += S / 5;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "waiting for the answer");
    t += S / 5;
    recv = 3;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "answered");
    t += 10 * S;
    recv = 4;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "still alive");

    /* Slept, the session didn't live: reconnect within the probe window. */
    t += 300 * S;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_PING, "wake 2: ping");
    t += 2 * S;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "inside the window");
    t += 1 * S;
    CHECK(bt_keep_tick(&k, &conn_b, t, recv, DEAD, PROBE) == BT_KEEP_CLOSE, "no answer: reconnect");

    /* Gaps under dead-after count as silence, as stock's idle timer does. */
    bt_keep_t q = {0};
    t = 1000 * S;
    recv = 1;
    bt_keep_tick(&q, &conn_a, t, recv, DEAD, PROBE);
    t += 15 * S;
    CHECK(bt_keep_tick(&q, &conn_a, t, recv, DEAD, PROBE) == BT_KEEP_NOTHING, "15 s quiet");
    t += 5 * S;
    CHECK(bt_keep_tick(&q, &conn_a, t, recv, DEAD, PROBE) == BT_KEEP_CLOSE, "20 s quiet: dead");

    printf(failures ? "keep_session: %d failed\n" : "keep_session: all passed\n", failures);
    return failures ? 1 : 0;
}
