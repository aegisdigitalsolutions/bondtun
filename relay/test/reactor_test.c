/* The S26 borrowing a line (tools/android/relay_reactor.c): the real engine
 * client behind the Android reactor, a real server (relay/test/harness.c
 * server, started by reactor_test.sh) and a real lender in this process.
 *
 *   reactor_test PORT AUTHKEY
 *
 * Checks that a borrowed line carries traffic both ways next to the phone's
 * own line, that a lender that vanishes without a word is noticed by its
 * missing acks and the tunnel keeps going once the line is taken out, that the
 * line can come back, that it follows the client to a backup server
 * (engine-patches.sh 20), and that nothing is freed twice or left behind. */
#include "bt_relay.h"
#include "libmqvpn.h"
#include "reactor.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define CHECK(c)                                                                  \
    do {                                                                          \
        if (!(c)) {                                                               \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #c); \
            exit(1);                                                              \
        }                                                                         \
    } while (0)

/* BorrowedLines.kt: a line whose lender has said nothing for this long goes */
#define SILENT_MS 8000

static const uint8_t TOKEN[8] = {1, 2, 3, 4, 5, 6, 7, 8};
static const uint8_t WRONG[8] = {8, 7, 6, 5, 4, 3, 2, 1};
/* engine-patches.sh 20 */
int mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni,
                                const char *key, int insecure, const char *pin,
                                const struct sockaddr *addr, socklen_t addrlen);
static mqvpn_android_reactor_t *g_r;
static mqvpn_client_t *g_c;
static int g_ready;
static uint8_t g_ip[4];
static uint64_t g_echoed, g_sent, g_last_hello;

static uint64_t
now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static uint64_t
clock_us(void *ctx)
{
    (void)ctx;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static int
udp(int port)
{
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(fd >= 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    CHECK(bind(fd, (struct sockaddr *)&a, sizeof(a)) == 0);
    CHECK(fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
    return fd;
}

static struct sockaddr_in
name_of(int fd)
{
    struct sockaddr_in a;
    socklen_t l = sizeof(a);
    CHECK(getsockname(fd, (struct sockaddr *)&a, &l) == 0);
    return a;
}

static void
on_tun(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)pkt;
    (void)len;
    (void)ctx;
    g_echoed++;
}

static void
on_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    (void)ctx;
    memcpy(g_ip, info->assigned_ip, 4);
    g_ready = 1;
}

static void
send_packet(void)
{
    uint8_t b[1200] = {0x45, 0, 1200 >> 8, 1200 & 255, 0, 0, 0, 0, 64, 17};
    memcpy(b + 12, g_ip, 4);
    memset(b + 16, 1, 4);
    /* many flows, so the scheduler has something to spread */
    uint16_t sport = (uint16_t)(40000 + g_sent % 32);
    b[20] = (uint8_t)(sport >> 8);
    b[21] = (uint8_t)sport;
    b[22] = 0x13;
    b[23] = 0x88;
    b[24] = 1180 >> 8;
    b[25] = 1180 & 255;
    uint32_t s = 0;
    for (int i = 0; i < 20; i += 2) s += (uint32_t)(b[i] << 8 | b[i + 1]);
    while (s >> 16) s = (s & 0xffff) + (s >> 16);
    b[10] = (uint8_t)(~s >> 8);
    b[11] = (uint8_t)~s;
    if (mqvpn_client_on_tun_packet(g_c, b, sizeof(b)) == MQVPN_OK) g_sent++;
}

/* The engine thread for ms, offering pps packets a second; says hello on
 * `borrowed` every 2 s, as BorrowedLines.kt does. */
static void
run(int ms, int pps, mqvpn_path_handle_t borrowed)
{
    uint64_t t0 = now_ms(), sent = 0;
    for (;;) {
        uint64_t t = now_ms() - t0;
        if (t >= (uint64_t)ms) return;
        while (sent < t * (uint64_t)pps / 1000) {
            send_packet();
            sent++;
        }
        if (borrowed >= 0 && now_ms() - g_last_hello >= 2000) {
            g_last_hello = now_ms();
            CHECK(mqvpn_android_reactor_relay_hello(g_r, borrowed) == 0);
        }
        CHECK(mqvpn_android_reactor_wait(g_r, g_c, 1) >= 0);
        mqvpn_client_tick(g_c);
    }
}

static mqvpn_path_info_t
info(mqvpn_path_handle_t h)
{
    mqvpn_path_info_t p[8];
    int n = 0;
    for (int i = 0; i < 8; i++) p[i].struct_size = sizeof(p[i]);
    mqvpn_client_get_paths(g_c, p, 8, &n);
    for (int i = 0; i < n; i++)
        if (p[i].handle == h) return p[i];
    CHECK(!"no such path");
    return p[0];
}

static bt_lender_t *
lend(int fd)
{
    bt_lender_opts_t o;
    memset(&o, 0, sizeof(o));
    o.struct_size = sizeof(o);
    o.listen_fd = fd;
    memcpy(o.token, TOKEN, 8);
    snprintf(o.name, sizeof(o.name), "iPhone");
    o.uplink_ifindex[BT_UPLINK_CELL] = -1; /* offered, not pinned */
    bt_lender_t *l = bt_lender_start(&o);
    CHECK(l);
    return l;
}

/* What the lender offers this device now. */
static int
offer(const struct sockaddr_in *lender)
{
    int fd = udp(0);
    uint8_t buf[256], mask = 0;
    char name[40];
    CHECK(bt_relay_probe_send(fd, (const struct sockaddr *)lender, sizeof(*lender), TOKEN) == 0);
    for (int i = 0; i < 100; i++) {
        ssize_t n = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
        if (n > 0) {
            CHECK(bt_relay_parse_offer(buf, (size_t)n, &mask, name, sizeof(name)) == 1);
            CHECK(strcmp(name, "iPhone") == 0);
            close(fd);
            return mask;
        }
        usleep(10000);
    }
    CHECK(!"no offer");
    return -1;
}

static mqvpn_path_handle_t
borrow(int fd, const struct sockaddr_in *lender, const struct sockaddr_in *server,
       const uint8_t *token)
{
    g_last_hello = now_ms();
    return mqvpn_android_reactor_add_relay(
        g_r, g_c, fd, "iPhone cell", (const struct sockaddr *)lender, sizeof(*lender),
        (const struct sockaddr *)server, sizeof(*server), BT_UPLINK_CELL, token, 0);
}

static void
take_out(mqvpn_path_handle_t h, int fd)
{
    mqvpn_android_reactor_remove_path(g_r, g_c, h);
    close(fd);
    CHECK(mqvpn_android_reactor_path_released(g_r, g_c, h) == MQVPN_OK);
    bt_relay_status_t st;
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == -1);
}

static mqvpn_client_t *
new_client(int port, const char *key)
{
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", port);
    mqvpn_config_set_auth_key(cfg, key);
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_clock(cfg, clock_us, NULL);
    mqvpn_config_set_scheduler(cfg, MQVPN_SCHED_WLB);
    mqvpn_config_set_request_server_scheduler(cfg, 1);
    mqvpn_client_callbacks_t cbs = MQVPN_CLIENT_CALLBACKS_INIT;
    cbs.tun_output = on_tun;
    cbs.tunnel_config_ready = on_ready;
    mqvpn_client_t *c = mqvpn_client_new(cfg, &cbs, NULL);
    mqvpn_config_free(cfg);
    CHECK(c);
    g_ready = 0;
    return c;
}

/* The server doesn't answer: the client goes to another one, and the line it
 * has borrowed goes along. */
static void
switch_server(const struct sockaddr_in *server, const char *key, const struct sockaddr_in *lender)
{
    int deaf = udp(0), own_fd = udp(0), fd = udp(0);
    struct sockaddr_in down = name_of(deaf);
    g_c = new_client(ntohs(down.sin_port), "another key");
    CHECK(mqvpn_android_reactor_add_path(g_r, g_c, own_fd, "cellular-1", 0, 0, 0) >= 0);
    CHECK(mqvpn_client_set_server_addr(g_c, (struct sockaddr *)&down, sizeof(down)) == 0);
    CHECK(mqvpn_client_connect(g_c) == 0);
    mqvpn_path_handle_t h = borrow(fd, lender, &down, TOKEN);
    CHECK(h >= 0);
    run(2000, 0, h);
    CHECK(!g_ready);
    CHECK(mqvpn_bondtun_switch_server(g_c, "127.0.0.1", ntohs(server->sin_port), "", key, 1, "",
                                      (const struct sockaddr *)server, sizeof(*server)) == 0);
    mqvpn_android_reactor_relay_set_server(g_r, (const struct sockaddr *)server, sizeof(*server));
    for (int i = 0; i < 100 && !g_ready; i++) run(50, 0, h);
    CHECK(g_ready);
    mqvpn_client_set_tun_active(g_c, 1, -1);
    run(1500, 200, h);
    mqvpn_path_info_t b0 = info(h);
    run(2000, 2000, h);
    mqvpn_path_info_t b1 = info(h);
    printf("on the other server: borrowed tx %llu KB rx %llu KB\n",
           (unsigned long long)(b1.bytes_tx - b0.bytes_tx) / 1000,
           (unsigned long long)(b1.bytes_rx - b0.bytes_rx) / 1000);
    CHECK(b1.bytes_tx - b0.bytes_tx > 100000 && b1.bytes_rx - b0.bytes_rx > 100000);
    mqvpn_android_reactor_client_destroy(g_r, g_c);
    close(fd);
    close(own_fd);
    close(deaf);
}

int
main(int argc, char **argv)
{
    CHECK(argc == 3);
    struct sockaddr_in server = {.sin_family = AF_INET,
                                 .sin_port = htons((uint16_t)atoi(argv[1]))};
    server.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    g_r = mqvpn_android_reactor_new();
    CHECK(g_r);
    g_c = new_client(atoi(argv[1]), argv[2]);

    /* this phone's own line, as PathManager.kt adds it */
    int own_fd = udp(0);
    mqvpn_path_handle_t own = mqvpn_android_reactor_add_path(g_r, g_c, own_fd, "cellular-1", 0, 0, 0);
    CHECK(own >= 0);
    CHECK(mqvpn_client_set_server_addr(g_c, (struct sockaddr *)&server, sizeof(server)) == 0);
    CHECK(mqvpn_client_connect(g_c) == 0);
    for (int i = 0; i < 100 && !g_ready; i++) run(50, 0, -1);
    CHECK(g_ready);
    mqvpn_client_set_tun_active(g_c, 1, -1);

    bt_relay_status_t st;
    CHECK(mqvpn_android_reactor_relay_status(g_r, own, &st) == -1); /* not a borrowed line */
    CHECK(mqvpn_android_reactor_relay_hello(g_r, own) == -1);

    int lender_fd = udp(0);
    struct sockaddr_in lender = name_of(lender_fd);
    bt_lender_t *l = lend(lender_fd);
    bt_relay_set_name("S26");

    /* a different team key: refused, and it says so */
    int fd = udp(0);
    mqvpn_path_handle_t h = borrow(fd, &lender, &server, WRONG);
    CHECK(h >= 0);
    run(500, 0, h);
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0);
    CHECK(st.last_status == BT_ACK_BADTOKEN);
    take_out(h, fd);

    /* borrowed: carries traffic both ways, and so does the phone's own line */
    fd = udp(0);
    h = borrow(fd, &lender, &server, TOKEN);
    CHECK(h >= 0);
    run(1500, 200, h);
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0);
    CHECK(st.last_status == BT_ACK_UP && st.acked_ms > 0);
    CHECK(info(h).status == MQVPN_PATH_ACTIVE);
    mqvpn_path_info_t b0 = info(h), o0 = info(own);
    uint64_t s0 = g_sent, e0 = g_echoed;
    run(3000, 2000, h);
    run(300, 0, h);
    mqvpn_path_info_t b1 = info(h), o1 = info(own);
    printf("both lines up: %.1f%% back, borrowed tx %llu KB rx %llu KB, own tx %llu KB rx %llu KB\n",
           100.0 * (double)(g_echoed - e0) / (double)(g_sent - s0),
           (unsigned long long)(b1.bytes_tx - b0.bytes_tx) / 1000,
           (unsigned long long)(b1.bytes_rx - b0.bytes_rx) / 1000,
           (unsigned long long)(o1.bytes_tx - o0.bytes_tx) / 1000,
           (unsigned long long)(o1.bytes_rx - o0.bytes_rx) / 1000);
    CHECK(b1.bytes_tx - b0.bytes_tx > 200000 && b1.bytes_rx - b0.bytes_rx > 200000);
    CHECK(o1.bytes_tx - o0.bytes_tx > 200000 && o1.bytes_rx - o0.bytes_rx > 200000);
    CHECK((g_echoed - e0) * 100 >= (g_sent - s0) * 98);

    /* the lender knows who that was, and leaves one out by name */
    bt_borrower_t who[4];
    CHECK(bt_lender_borrowers(l, who, 4) == 1);
    CHECK(strcmp(who[0].name, "S26") == 0);
    CHECK(who[0].up_bytes > 200000 && who[0].down_bytes > 200000);
    bt_lender_set_blocked(l, "iPad\nS2\nS26 Ultra");
    CHECK(offer(&lender) == 1);
    run(2500, 0, h);
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0 && st.last_status == BT_ACK_UP);
    bt_lender_set_blocked(l, "iPad\nS26");
    CHECK(offer(&lender) == BT_OFFER_NOT_YOU);
    run(2500, 0, h);
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0 && st.last_status == BT_ACK_DOWN);
    bt_lender_set_blocked(l, "");
    run(2500, 0, h);
    CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0 && st.last_status == BT_ACK_UP);
    printf("left out by name and let back in\n");

    /* the iPhone walks off: its port stays, nobody answers */
    bt_lender_stop(l);
    uint64_t gone = now_ms(), worst = 0;
    while (1) {
        uint64_t e = g_echoed;
        run(250, 1000, h);
        uint64_t got = g_echoed - e;
        uint64_t at = now_ms() - gone;
        if (got < 200) worst = at; /* under 80% of what was offered came back */
        CHECK(mqvpn_android_reactor_relay_status(g_r, h, &st) == 0);
        if (now_ms() > st.acked_ms + SILENT_MS) break;
        CHECK(at < 15000);
    }
    printf("lender gone: noticed after %llu ms; traffic thin until %llu ms\n",
           (unsigned long long)(now_ms() - gone), (unsigned long long)worst);
    take_out(h, fd);
    run(1000, 1000, -1);
    s0 = g_sent, e0 = g_echoed;
    run(2000, 1000, -1);
    run(300, 0, -1);
    printf("after taking it out: %.1f%% back on the own line\n",
           100.0 * (double)(g_echoed - e0) / (double)(g_sent - s0));
    CHECK((g_echoed - e0) * 100 >= (g_sent - s0) * 98);

    /* an iPhone at the edge of the hotspot's reach: in and out, over and over */
    char junk[2048];
    while (recv(lender_fd, junk, sizeof(junk), 0) > 0) {}
    l = lend(lender_fd);
    for (int i = 0; i < 25; i++) {
        fd = udp(0);
        h = borrow(fd, &lender, &server, TOKEN);
        CHECK(h >= 0);
        run(250, 1000, h);
        CHECK(info(h).status == MQVPN_PATH_ACTIVE);
        take_out(h, fd);
        run(50, 1000, -1);
    }
    s0 = g_sent, e0 = g_echoed;
    run(1000, 1000, -1);
    run(300, 0, -1);
    printf("after 25 times in and out: %.1f%% back\n",
           100.0 * (double)(g_echoed - e0) / (double)(g_sent - s0));
    CHECK((g_echoed - e0) * 100 >= (g_sent - s0) * 98);

    /* it comes back for good */
    fd = udp(0);
    h = borrow(fd, &lender, &server, TOKEN);
    CHECK(h >= 0);
    run(1500, 200, h);
    b0 = info(h);
    run(1500, 2000, h);
    CHECK(info(h).bytes_rx - b0.bytes_rx > 50000);

    /* its socket closed behind the reactor's back: said once, taken out */
    close(fd);
    run(50, 0, -1);
    CHECK(mqvpn_android_reactor_take_bad_fd(g_r) == h);
    mqvpn_android_reactor_remove_path(g_r, g_c, h);
    CHECK(mqvpn_android_reactor_path_released(g_r, g_c, h) == MQVPN_OK);

    /* the switch goes off with a line still borrowed */
    fd = udp(0);
    h = borrow(fd, &lender, &server, TOKEN);
    CHECK(h >= 0);
    run(500, 200, h);
    mqvpn_android_reactor_client_destroy(g_r, g_c);
    CHECK(fcntl(fd, F_GETFD) != -1); /* never closed for us */
    close(fd);
    close(own_fd);
    switch_server(&server, argv[2], &lender);
    mqvpn_android_reactor_free(g_r);
    bt_lender_stop(l);
    close(lender_fd);
    printf("reactor_test: ok\n");
    return 0;
}
