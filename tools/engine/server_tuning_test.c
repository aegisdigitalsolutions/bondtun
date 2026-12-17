/* Tests for server_tuning.c (the server's own sending, from
 * /etc/mqvpn/bondtun.conf), built alone with fake engine setters:
 * cc -std=c11 -Wall -Wextra -Werror. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char calls[64][96];
static int ncalls;
static int
fake_set(const char *algo, const char *name, double v)
{
    if (ncalls < 64) snprintf(calls[ncalls++], sizeof calls[0], "%s.%s=%g", algo, name, v);
    return strcmp(name, "nope") == 0 ? -1 : 0;
}

static int limits_called;
static uint64_t g_limit, g_start;
static uint32_t g_follow, g_window, g_burst;
static void
fake_limits(uint64_t limit, uint32_t follow, uint32_t window, uint64_t start, uint32_t burst)
{
    limits_called++;
    g_limit = limit, g_follow = follow, g_window = window, g_start = start, g_burst = burst;
}

static int queue_called, hold_called;
static uint32_t g_queue, g_hold;
static size_t g_fq;
static void
fake_queue(uint32_t packets, size_t fair_queue_bytes)
{
    queue_called++;
    g_queue = packets, g_fq = fair_queue_bytes;
}
static void
fake_hold(uint32_t packets)
{
    hold_called++;
    g_hold = packets;
}

static int voice_called, g_nvoice;
static uint16_t g_voice[16];
static void
fake_voice(const uint16_t *ports, int n)
{
    voice_called++;
    g_nvoice = n;
    for (int i = 0; i < n && i < 16; i++) g_voice[i] = ports[i];
}

static char logs[64][200];
static int nlogs;
static void
fake_log(const char *m)
{
    if (nlogs < 64) snprintf(logs[nlogs++], sizeof logs[0], "%s", m);
}

#define BT_SET_CC fake_set
#define BT_SET_LIMITS fake_limits
#define BT_SET_QUEUE fake_queue
#define BT_SET_HOLD fake_hold
#define BT_SET_VOICE fake_voice
#define BT_LOG fake_log
#include "server_tuning.c"

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void
reset(void)
{
    ncalls = nlogs = limits_called = queue_called = hold_called = voice_called = g_nvoice = 0;
    g_limit = g_start = 0, g_follow = g_window = g_burst = g_queue = g_hold = 0, g_fq = 0;
}

static int
write_conf(char *path, const char *text)
{
    int fd = mkstemp(path);
    FILE *f = fdopen(fd, "w");
    if (!f) return -1;
    fputs(text, f);
    fclose(f);
    return 0;
}

static int
called(const char *s)
{
    for (int i = 0; i < ncalls; i++)
        if (strcmp(calls[i], s) == 0) return 1;
    return 0;
}

static int
logged(const char *s)
{
    for (int i = 0; i < nlogs; i++)
        if (strstr(logs[i], s)) return 1;
    return 0;
}

int
main(void)
{
    /* 1. No file: nothing changes, the engine's own everywhere. */
    CHECK(bondtun_server_tuning("/nonexistent/bondtun.conf") == -1, "no file");
    CHECK(ncalls == 0 && limits_called == 0 && queue_called == 0 && hold_called == 0,
          "no file sets nothing");

    /* 2. The same [BBR2] / [BBR] keys as a phone's profile, and [Send]. */
    char path[] = "/tmp/bt_tuning_XXXXXX";
    CHECK(write_conf(path, "# the server's own sending (downloads)\n"
                           "[BBR2]\n"
                           "loss-threshold = 10\n"
                           "pacing-gains = 1.5, 0.75, 1, 1, 1.1, 1, 1, 1\n"
                           "  ; a note\n"
                           "nope = 3\n"
                           "\n"
                           "[BBR]\n"
                           "cwnd-gain = 3\n"
                           "[Send]\n"
                           "follow-percent = 125\n"
                           "limit-mbps = 18\n"
                           "burst-kb = 32\n"
                           "queue = 128\n"
                           "fair-queue-kb = 512\n"
                           "hold-limit = 40\n"
                           "[Other]\n"
                           "x = 1\n"
                           "outside a key\n") == 0, "test file");
    int n = bondtun_server_tuning(path);
    CHECK(called("bbr2.loss-threshold=10"), "a BBR2 number");
    CHECK(called("bbr2.pacing-gain-1=1.5") && called("bbr2.pacing-gain-5=1.1") && called("bbr2.pacing-gain-8=1"),
          "the 8 pacing gains, one by one");
    CHECK(called("bbr.cwnd-gain=3"), "a BBR number");
    CHECK(logged("bbr2.nope") && logged("refused"), "an unknown number is refused, and said");
    CHECK(limits_called == 1, "the limits are set once: %d", limits_called);
    CHECK(g_limit == 18000000 && g_follow == 125 && g_burst == 32 * 1024, "[Send]: %llu %u %u",
          (unsigned long long)g_limit, g_follow, g_burst);
    CHECK(g_window == 0 && g_start == 0, "[Send] left out stays 0, the engine's own: %u %llu", g_window,
          (unsigned long long)g_start);
    CHECK(queue_called == 1 && g_queue == 128 && g_fq == 512 * 1024, "queue and fair queue: %d %u %zu",
          queue_called, g_queue, g_fq);
    CHECK(hold_called == 1 && g_hold == 19065, "hold limit 40 MB as packets, as the phones count: %d %u",
          hold_called, g_hold);
    CHECK(logged("[Other]"), "an unknown section is said");
    CHECK(n == 9, "9 settings applied (the 8 gains are one): %d", n);
    remove(path);

    /* 3. [Send] values outside what each takes are refused and said; the rest
     * stay the engine's own, not the last file's. */
    reset();
    char path2[] = "/tmp/bt_tuning_XXXXXX";
    CHECK(write_conf(path2, "[send]\n"
                            "follow-window-ms = 50\n"
                            "queue = 4\n"
                            "burst-kb = 1.5\n"
                            "fair-queue-kb = -1\n"
                            "follow-percent = lots\n"
                            "limit-mbps = 2.5\n"
                            "hold-limit = 0\n") == 0, "test file 2");
    n = bondtun_server_tuning(path2);
    CHECK(logged("send.follow-window-ms = 50 refused") && logged("send.queue = 4 refused")
              && logged("send.burst-kb = 1.5 refused") && logged("send.fair-queue-kb = -1 refused")
              && logged("send.follow-percent = lots refused"),
          "out of range, not whole, negative and not a number are refused");
    CHECK(g_limit == 2500000, "a part of a Mbit/s is fine: %llu", (unsigned long long)g_limit);
    CHECK(g_window == 0 && g_burst == 0 && g_follow == 0 && g_queue == 0 && g_fq == 0 && g_hold == 0,
          "refused and left out are the engine's own");
    CHECK(n == 2, "2 settings applied: %d", n);
    CHECK(voice_called == 0, "voice ports left out: the built-in ones stay");
    remove(path2);

    /* 4. voice-ports: a list replaces the built-in Wi-Fi Calling and SIP ports; off
     * copies none; a bad list is refused and changes nothing. */
    reset();
    char path3[] = "/tmp/bt_tuning_XXXXXX";
    CHECK(write_conf(path3, "[Send]\nvoice-ports = 4500, 500, 5060, 10000\n") == 0, "test file 3");
    n = bondtun_server_tuning(path3);
    CHECK(n == 1 && voice_called == 1 && g_nvoice == 4 && g_voice[3] == 10000, "a voice port list: %d %d", n, g_nvoice);
    remove(path3);
    reset();
    char path4[] = "/tmp/bt_tuning_XXXXXX";
    CHECK(write_conf(path4, "[Send]\nvoice-ports = off\n") == 0, "test file 4");
    n = bondtun_server_tuning(path4);
    CHECK(n == 1 && voice_called == 1 && g_nvoice == 0, "off: no voice copies");
    remove(path4);
    reset();
    char path5[] = "/tmp/bt_tuning_XXXXXX";
    CHECK(write_conf(path5, "[Send]\nvoice-ports = 4500, 70000\n") == 0, "test file 5");
    n = bondtun_server_tuning(path5);
    CHECK(n == 0 && voice_called == 0 && logged("send.voice-ports = 4500, 70000 refused"), "a bad port is refused");
    remove(path5);

    printf(failures ? "server_tuning tests: %d failed\n" : "server_tuning tests: all passed\n", failures);
    return failures != 0;
}
