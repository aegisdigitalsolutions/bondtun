/* Tests for cc_knobs.c (the BBR/BBR2 numbers as settings), built alone with
 * fake numbers of every type: cc -std=c11 -Wall -Wextra -Werror. */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static float gain = 2.885f;
static uint32_t wait_us = 2000000;
static uint64_t rtt_ms = 100;
static int rounds = 5;
static bool in_startup = 1;
static uint8_t events = 8;
static uint32_t cwnd_bytes = 4 * 1436;
static float thresh = 0.02f;
static float cycle[2] = {1.25f, 0.75f};

#define BT_FN(n) test_##n
#define BT_KNOB_LIST                                             \
    {"gain", &gain, 'f', 1, 0.1, 10, 0},                         \
    {"wait-ms", &wait_us, 'u', 1000, 1, 600000, 0},              \
    {"rtt-ms", &rtt_ms, 'U', 1, 1, 10000, 0},                    \
    {"rounds", &rounds, 'i', 1, 1, 1000, 0},                     \
    {"in-startup", &in_startup, 'b', 1, 0, 1, 0},                \
    {"events", &events, 'c', 1, 0, 255, 0},                      \
    {"min-cwnd", &cwnd_bytes, 'u', 1436, 1, 100000, 0},          \
    {"loss-threshold", &thresh, 'f', 0.01, 0, 100, 0},           \
    {"pacing-gain-1", &cycle[0], 'f', 1, 0.1, 5, 0},             \
    {"pacing-gain-2", &cycle[1], 'f', 1, 0.1, 5, 0},
#include "cc_knobs.c"

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static double
now(const char *name)
{
    double v = -1;
    CHECK(test_get(name, &v) == 0, "get %s", name);
    return v;
}

static int
near(double a, double b)
{
    return a - b < 1e-4 && b - a < 1e-4;
}

int
main(void)
{
    double v;
    /* the protocol's own values, in profile units */
    CHECK(test_base("gain", &v) == 0 && near(v, 2.885), "base gain %f", v);
    CHECK(test_base("wait-ms", &v) == 0 && near(v, 2000), "base wait %f", v);
    CHECK(test_base("min-cwnd", &v) == 0 && near(v, 4), "base min-cwnd %f", v);
    CHECK(test_base("loss-threshold", &v) == 0 && near(v, 2), "base loss %f", v);

    /* setting scales into the engine's units */
    CHECK(test_set("loss-threshold", 10) == 0 && near(thresh, 0.10), "loss 10%% -> %f", thresh);
    CHECK(test_set("wait-ms", 500) == 0 && wait_us == 500000, "500 ms -> %u us", wait_us);
    CHECK(test_set("min-cwnd", 8) == 0 && cwnd_bytes == 8 * 1436, "8 packets -> %u bytes", cwnd_bytes);
    CHECK(test_set("rtt-ms", 40) == 0 && rtt_ms == 40, "rtt %llu", (unsigned long long)rtt_ms);
    CHECK(test_set("pacing-gain-2", 1) == 0 && near(cycle[1], 1), "cycle 2 %f", cycle[1]);
    CHECK(near(now("loss-threshold"), 10), "read back loss %f", now("loss-threshold"));

    /* whole numbers round to nearest; booleans and bytes too */
    CHECK(test_set("rounds", 6.6) == 0 && rounds == 7, "rounds %d", rounds);
    CHECK(test_set("events", 0) == 0 && events == 0, "events %u", events);
    CHECK(test_set("in-startup", 0) == 0 && !in_startup, "in-startup off");

    /* past the usual range: taken. Physically impossible: refused, left as it was */
    CHECK(test_set("gain", 50) == 0 && near(gain, 50), "gain 50 taken");
    CHECK(test_set("rounds", 5000) == 0 && rounds == 5000, "rounds past usual taken");
    CHECK(test_set("wait-ms", 0) == -2 && wait_us == 500000, "0 ms refused (a divisor)");
    CHECK(test_set("events", 256) == -2 && events == 0, "256 doesn't fit a byte");
    CHECK(test_set("wait-ms", 5e6) == -2 && wait_us == 500000, "past what 32 bits hold in us");
    CHECK(test_set("gain", -1) == -2, "negative gain refused");
    CHECK(test_set("gain", 0.0 / 0.0) == -2, "NaN refused");
    CHECK(test_set("no-such", 1) == -1, "unknown name");
    CHECK(test_set(NULL, 1) == -1, "no name");
    CHECK(test_get("no-such", &v) == -1, "unknown get");

    /* reset puts every number back to the protocol's */
    test_reset();
    CHECK(near(thresh, 0.02) && wait_us == 2000000 && cwnd_bytes == 4 * 1436 && rtt_ms == 100 &&
              rounds == 5 && in_startup && events == 8 && near(cycle[1], 0.75),
          "reset: loss %f wait %u cwnd %u rtt %llu rounds %d startup %d events %u cycle %f", thresh,
          wait_us, cwnd_bytes, (unsigned long long)rtt_ms, rounds, in_startup, events, cycle[1]);
    /* and the base stays the protocol's after changes */
    CHECK(test_set("gain", 3) == 0 && test_base("gain", &v) == 0 && near(v, 2.885), "base kept");

    /* describe: only what a profile set, in profile units */
    test_reset();
    char buf[256];
    CHECK(test_describe(buf, sizeof buf, 0, "t") == 0, "nothing set: empty");
    CHECK(test_set("gain", 4.5) == 0 && test_set("wait-ms", 300) == 0, "set two");
    int n = test_describe(buf, sizeof buf, 0, "t");
    CHECK(n > 0 && strcmp(buf, "t.gain=4.5;t.wait-ms=300;") == 0, "describe: %s", buf);
    CHECK(test_describe(buf, 8, 0, "t") == -1, "too small: -1");

    /* by position, for one connection's own set */
    int gi = test_index("gain"), wi = test_index("wait-ms");
    CHECK(gi == 0 && wi == 1 && test_index("no-such") == -1, "index %d %d", gi, wi);
    CHECK(test_check(gi, 100) == 0 && test_check(gi, -1) == -2 && test_check(99, 1) == -1, "check");
    double saved[16];
    test_save(saved);
    test_put(gi, 7);
    CHECK(near(gain, 7), "put %f", gain);
    test_restore(saved);
    CHECK(near(gain, 4.5) && wait_us == 300000, "restore %f %u", gain, wait_us);
    CHECK(test_count() == 10, "count %d", test_count());

    printf(failures ? "cc knob tests: %d failed\n" : "cc knob tests: all passed\n", failures);
    return failures ? 1 : 0;
}
