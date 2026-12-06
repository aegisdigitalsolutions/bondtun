/* Tests for tun_reader.c (the S26's TUN read on the engine thread), built
 * alone with a fake core and a datagram socket pair standing in for the TUN
 * (one read, one packet, as a TUN gives them):
 * cc -std=c11 -Wall -Wextra -Werror. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* The fake core: takes packets while it has room, then refuses them all
 * (backpressure) until a test gives it room again. "bad..." is a packet it
 * rejects outright, as the core does a malformed one. */
static int room = 1000;
static char took[64][32];
static int ntook;
static int
fake_readable(void *client)
{
    (void)client;
    return room > 0;
}
static int
fake_feed(void *client, const uint8_t *pkt, size_t len)
{
    (void)client;
    if (room <= 0) return -9;
    if (len >= 3 && !memcmp(pkt, "bad", 3)) return -2;
    room--;
    if (ntook < 64) snprintf(took[ntook++], sizeof took[0], "%.*s", (int)(len < 31 ? len : 31), (const char *)pkt);
    return 0;
}

static int nlogs;
static char lastlog[200];
#define BT_TUN_READABLE(client) fake_readable(client)
#define BT_TUN_FEED(client, pkt, len) fake_feed(client, pkt, len)
#define BT_TUN_AGAIN (-9)
#define BT_TUN_LOG(...) (nlogs++, snprintf(lastlog, sizeof lastlog, __VA_ARGS__))
#include "tun_reader.c"

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static bt_tun_t tun;
static int app, kernel; /* app: what apps write into; kernel: the TUN end the reader holds */
static int client_marker;
static void *client = &client_marker;

static void
fresh(void)
{
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) != 0) {
        perror("socketpair");
        _exit(2);
    }
    app = sv[0], kernel = sv[1];
    room = 1000, ntook = 0, nlogs = 0;
    bt_tun_set(&tun, kernel);
}

static void
send_packets(const char *prefix, int from, int to)
{
    char p[32];
    for (int i = from; i <= to; i++) {
        int n = snprintf(p, sizeof p, "%s%d", prefix, i);
        if (write(app, p, (size_t)n) != n) perror("write");
    }
}

static int
waiting(void) /* packets still unread in the TUN */
{
    int n = 0;
    char b[64];
    while (recv(kernel, b, sizeof b, MSG_DONTWAIT) > 0) n++;
    return n;
}

static void
done(void)
{
    bt_tun_set(&tun, -1);
    close(app);
    close(kernel);
}

int
main(void)
{
    /* 1. Setting the TUN makes it non-blocking; no TUN, no client: nothing to poll. */
    fresh();
    CHECK(fcntl(kernel, F_GETFL) & O_NONBLOCK, "the TUN is read without blocking");
    CHECK(bt_tun_before_poll(&tun, client) == 1, "a TUN and a core that takes packets: poll it");
    CHECK(bt_tun_before_poll(&tun, NULL) == 0 && bt_tun_drain(&tun, NULL, 64) == 0, "no client: nothing");
    done();
    CHECK(bt_tun_before_poll(&tun, client) == 0, "no TUN: nothing to poll");

    /* 2. Everything waiting is read in one go, in order, and the read stops at empty. */
    fresh();
    send_packets("p", 1, 5);
    CHECK(bt_tun_drain(&tun, client, 64) == 5, "5 packets handed over");
    CHECK(ntook == 5 && !strcmp(took[0], "p1") && !strcmp(took[4], "p5"), "in order: %d", ntook);
    CHECK(waiting() == 0, "the TUN is empty");
    done();

    /* 3. A budget per poll, so the lines and timers get their turn. */
    fresh();
    send_packets("p", 1, 10);
    int a = bt_tun_drain(&tun, client, 4), b = bt_tun_drain(&tun, client, 4), c = bt_tun_drain(&tun, client, 4);
    CHECK(a == 4 && b == 4 && c == 2, "4 + 4 + 2: %d %d %d", a, b, c);
    done();

    /* 4. Backpressure: the refused packet is held, the TUN is left unread
     * (packets wait in the kernel), and nothing is lost once the core takes
     * packets again: the held one goes first. */
    fresh();
    room = 2;
    send_packets("p", 1, 4);
    CHECK(bt_tun_drain(&tun, client, 64) == 2, "2 taken before the core pushed back");
    CHECK(bt_tun_before_poll(&tun, client) == 0, "while the core refuses packets the TUN isn't polled");
    CHECK(bt_tun_drain(&tun, client, 64) == 0, "and not read");
    room = 100;
    CHECK(bt_tun_before_poll(&tun, client) == 1, "room again: poll the TUN");
    CHECK(ntook == 3 && !strcmp(took[2], "p3"), "the held packet went first: %d %s", ntook, ntook > 2 ? took[2] : "");
    CHECK(bt_tun_drain(&tun, client, 64) == 1 && !strcmp(took[3], "p4"), "then the rest");
    CHECK(ntook == 4, "p1-p4, none lost: %d", ntook);
    done();

    /* 5. The held packet refused again stays held. */
    fresh();
    room = 0;
    send_packets("p", 1, 1);
    room = 1;
    CHECK(bt_tun_drain(&tun, client, 64) == 1, "p1 taken");
    send_packets("p", 2, 2);
    CHECK(bt_tun_drain(&tun, client, 64) == 0, "p2 refused, held");
    room = 0;
    CHECK(bt_tun_before_poll(&tun, client) == 0, "still no room");
    room = 5;
    CHECK(bt_tun_before_poll(&tun, client) == 1 && ntook == 2 && !strcmp(took[1], "p2"), "p2 once there is room");
    done();

    /* 6. A packet the core rejects outright is its call: dropped, the read goes on. */
    fresh();
    send_packets("p", 1, 1);
    send_packets("bad", 2, 2);
    send_packets("p", 3, 3);
    CHECK(bt_tun_drain(&tun, client, 64) == 3 && ntook == 2 && !strcmp(took[1], "p3"), "bad2 dropped, p3 read");
    done();

    /* 7. A new TUN (or none) drops a held packet: it belonged to the old one. */
    fresh();
    room = 1;
    send_packets("p", 1, 2);
    bt_tun_drain(&tun, client, 64); /* p1 taken, p2 held */
    int sv[2];
    socketpair(AF_UNIX, SOCK_DGRAM, 0, sv);
    bt_tun_set(&tun, sv[1]);
    room = 10;
    CHECK(bt_tun_before_poll(&tun, client) == 1 && ntook == 1, "p2 from the old TUN is not sent: %d", ntook);
    bt_tun_set(&tun, -1);
    close(sv[0]);
    close(sv[1]);
    close(app);
    close(kernel);

    /* 8. A read error stops the reading, said once; it isn't polled again. */
    fresh();
    close(kernel);
    CHECK(bt_tun_drain(&tun, client, 64) == 0 && nlogs == 1 && strstr(lastlog, "tun read"), "said once: %s", lastlog);
    CHECK(bt_tun_before_poll(&tun, client) == 0 && bt_tun_drain(&tun, client, 64) == 0 && nlogs == 1,
          "not polled or read again");
    bt_tun_set(&tun, -1);
    close(app);

    /* 9. A 9000-byte packet (faxe-tun) comes through whole. */
    fresh();
    static uint8_t big[9000];
    memset(big, 'x', sizeof big);
    memcpy(big, "big", 3);
    CHECK(write(app, big, sizeof big) == (ssize_t)sizeof big, "write 9000");
    CHECK(bt_tun_drain(&tun, client, 64) == 1 && !strncmp(took[0], "bigxxx", 6), "9000 bytes in one packet");
    done();

    printf(failures ? "tun_reader tests: %d failed\n" : "tun_reader tests: all passed\n", failures);
    return failures != 0;
}
