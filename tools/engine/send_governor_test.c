/* Tests for send_governor.c (the upload limit and follow-%), built alone
 * with a fake clock: cc -std=c11 -Wall -Wextra -Werror. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef uint64_t xqc_usec_t;
static xqc_usec_t fake_now;
static xqc_usec_t xqc_monotonic_timestamp(void) { return fake_now; }
#include "send_governor.c"

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void
reset(void)
{
    xqc_bondtun_set_upload_limit(0);
    xqc_bondtun_set_follow(0, 1000, 10000000);
    xqc_bondtun_set_upload_burst(64 * 1024);
    fake_now = 1000000;
    xqc_bondtun_gov_forget();
}

/* Sends everything the governor allows for `us`, packet by packet. */
static uint64_t
send_for(uint64_t us, uint32_t pkt)
{
    uint64_t sent = 0, end = fake_now + us;
    for (long guard = 0; fake_now < end && guard < 10000000; guard++) {
        uint64_t delay = 0;
        if (xqc_bondtun_gov_allows(pkt, fake_now, &delay)) {
            xqc_bondtun_gov_on_sent(pkt, fake_now);
            sent += pkt;
        } else {
            CHECK(delay >= 1000, "a wait is at least 1 ms: %llu", (unsigned long long)delay);
            fake_now += delay;
        }
    }
    return sent;
}

int
main(void)
{
    uint64_t delay = 0;

    /* 1. Off unless set: everything goes. */
    reset();
    CHECK(xqc_bondtun_gov_rate(fake_now) == 0, "off");
    CHECK(xqc_bondtun_gov_allows(1u << 30, fake_now, &delay), "off lets anything go");

    /* 2. Upload limit 8 Mbit/s: the burst goes at once, then 1 MB a second. */
    reset();
    xqc_bondtun_set_upload_limit(8000000);
    CHECK(xqc_bondtun_gov_rate(fake_now) == 1000000, "8 Mbit/s is 1,000,000 bytes/s");
    uint64_t burst = 0;
    for (int guard = 0; guard < 100000 && xqc_bondtun_gov_allows(1200, fake_now, &delay); guard++) {
        xqc_bondtun_gov_on_sent(1200, fake_now);
        burst += 1200;
    }
    CHECK(burst >= 64 * 1024 - 1200 && burst <= 64 * 1024, "small ones go at once: %llu", (unsigned long long)burst);
    CHECK(delay >= 1000 && delay <= 2500, "then a short wait: %llu", (unsigned long long)delay);
    uint64_t sent = send_for(2000000, 1200);
    CHECK(sent > 1950000 && sent < 2050000, "2 s at 8 Mbit/s: %llu", (unsigned long long)sent);

    /* 3. Follow 125%: before anything is confirmed, start x 125%. */
    reset();
    xqc_bondtun_set_follow(125, 1000, 10000000);
    CHECK(xqc_bondtun_gov_rate(fake_now) == 1562500, "start 10 Mbit/s x 125%%: %llu",
          (unsigned long long)xqc_bondtun_gov_rate(fake_now));
    /* 200 KB confirmed in one 100 ms bin = 2 MB/s; the next bin follows 125% of it */
    for (int i = 0; i < 100; i++) {
        xqc_bondtun_gov_on_acked(2000, fake_now);
        fake_now += 1000;
    }
    fake_now += 1000;
    CHECK(xqc_bondtun_gov_delivered(fake_now) == 2000000, "2 MB/s confirmed: %llu",
          (unsigned long long)xqc_bondtun_gov_delivered(fake_now));
    CHECK(xqc_bondtun_gov_rate(fake_now) == 2500000, "follows at 125%%: %llu",
          (unsigned long long)xqc_bondtun_gov_rate(fake_now));

    /* 4. The best bin of the window: still there 0.5 s later with a 1 s window... */
    fake_now += 500000;
    xqc_bondtun_gov_on_acked(1000, fake_now);
    CHECK(xqc_bondtun_gov_delivered(fake_now + 100000) == 2000000, "best of the last second");
    /* ...but gone with a 300 ms window */
    xqc_bondtun_set_follow(125, 300, 10000000);
    CHECK(xqc_bondtun_gov_delivered(fake_now + 100000) == 10000, "only the last 300 ms: %llu",
          (unsigned long long)xqc_bondtun_gov_delivered(fake_now + 100000));
    /* the floor: 1 Mbit/s x 125% when little gets through */
    CHECK(xqc_bondtun_gov_rate(fake_now + 100000) == 156250, "floor 125,000 x 125%%: %llu",
          (unsigned long long)xqc_bondtun_gov_rate(fake_now + 100000));

    /* 5. Nothing confirmed for the whole window (idle): back to the start. */
    fake_now += 2000000;
    CHECK(xqc_bondtun_gov_rate(fake_now) == 1562500, "idle: start again: %llu",
          (unsigned long long)xqc_bondtun_gov_rate(fake_now));

    /* 6. Both: the lower one wins. */
    xqc_bondtun_set_upload_limit(4000000);
    CHECK(xqc_bondtun_gov_rate(fake_now) == 500000, "limit below follow: %llu",
          (unsigned long long)xqc_bondtun_gov_rate(fake_now));
    xqc_bondtun_set_upload_limit(400000000);
    CHECK(xqc_bondtun_gov_rate(fake_now) == 1562500, "follow below limit");

    /* 7. Following a line that takes 2.5 MB/s: it climbs to it and stays near
     *    125% of it, never far above. */
    reset();
    xqc_bondtun_set_follow(125, 1000, 1000000); /* start 1 Mbit/s */
    uint64_t line = 2500000, rate = 0;
    for (int bin = 0; bin < 60; bin++) {        /* 6 s in 100 ms steps */
        uint64_t r = xqc_bondtun_gov_rate(fake_now);
        uint64_t got = (r < line ? r : line) / 10; /* what the line carries this bin */
        for (int i = 0; i < 10; i++) {
            xqc_bondtun_gov_on_acked((uint32_t)(got / 10), fake_now);
            fake_now += 10000;
        }
        rate = xqc_bondtun_gov_rate(fake_now);
    }
    CHECK(rate >= 3000000 && rate <= 3200000, "settles near 125%% of the line: %llu", (unsigned long long)rate);

    /* 8. Burst size is a setting. */
    reset();
    xqc_bondtun_set_upload_limit(8000000);
    xqc_bondtun_set_upload_burst(8 * 1024);
    burst = 0;
    for (int guard = 0; guard < 100000 && xqc_bondtun_gov_allows(1024, fake_now, &delay); guard++) {
        xqc_bondtun_gov_on_sent(1024, fake_now);
        burst += 1024;
    }
    CHECK(burst == 8 * 1024, "8 KB burst: %llu", (unsigned long long)burst);

    /* 9. A check stamped a little before the last send (xquic passes times
     *    taken at different moments) must not refill the budget. */
    reset();
    xqc_bondtun_set_upload_limit(8000000);
    xqc_bondtun_set_upload_burst(8 * 1024);
    for (int i = 0; i < 8; i++) xqc_bondtun_gov_on_sent(1024, fake_now);
    CHECK(!xqc_bondtun_gov_allows(1024, fake_now - 500, &delay), "an older time gives no new budget");

    printf(failures ? "send_governor tests: %d failed\n" : "send_governor tests: all passed\n", failures);
    return failures != 0;
}
