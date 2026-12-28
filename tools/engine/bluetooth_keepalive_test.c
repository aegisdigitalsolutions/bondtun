/* The Bluetooth line on a real connection (tools/engine-patches.sh section 15):
 * while calls run on the other line for 40 s it gets no payload, only the
 * keep-alive, both ways, so the carrier's NAT keeps it open.
 * bluetooth_line_test.c can't see this: its made-up connection points at the
 * scheduler itself, a real one at its own copy.
 *   bluetooth_keepalive_test CERT KEY */
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "libmqvpn.h"
#include "mqvpn_bind_posix.h"

static int ready;
static uint8_t my_ip[4];

static double
now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int
udp_socket(struct sockaddr_in *a)
{
    socklen_t n = sizeof(*a);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    memset(a, 0, sizeof(*a));
    a->sin_family = AF_INET;
    a->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)a, sizeof(*a)) != 0) {
        perror("bind");
        exit(1);
    }
    getsockname(fd, (struct sockaddr *)a, &n);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    return fd;
}

static void
packet_out(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)pkt;
    (void)len;
    (void)ctx;
}

static void
config_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    if (ctx) {
        memcpy(my_ip, info->assigned_ip, 4);
        ready = 1;
    }
}

/* One 200-byte packet of a call. */
static void
say(mqvpn_client_t *c)
{
    uint8_t b[200] = {0x45, 0, 0, 200};
    uint32_t s = 0;
    b[8] = 64;
    b[9] = 17;
    memcpy(b + 12, my_ip, 4);
    memset(b + 16, 1, 4);
    b[20] = 0x40;
    b[22] = 0x40;
    b[25] = 180;
    for (int i = 0; i < 20; i += 2) s += (uint32_t)(b[i] << 8 | b[i + 1]);
    while (s >> 16) s = (s & 0xffff) + (s >> 16);
    b[10] = (uint8_t)(~s >> 8);
    b[11] = (uint8_t)~s;
    mqvpn_client_on_tun_packet(c, b, sizeof(b));
}

static void
bluetooth_bytes(mqvpn_client_t *c, uint64_t *tx, uint64_t *rx)
{
    mqvpn_path_info_t p[4];
    int n = 0;
    for (int i = 0; i < 4; i++) p[i].struct_size = sizeof(p[i]);
    mqvpn_client_get_paths(c, p, 4, &n);
    *tx = *rx = 0;
    for (int i = 0; i < n; i++) {
        if (!strcmp(p[i].name, "bluetooth") && p[i].status == MQVPN_PATH_STANDBY) {
            *tx = p[i].bytes_tx;
            *rx = p[i].bytes_rx;
        }
    }
}

int
main(int argc, char **argv)
{
    if (argc != 3) return 2;
    struct sockaddr_in sa, la;
    struct pollfd fds[3];
    void *sctx, *pctx[2];
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};

    mqvpn_config_t *cfg = mqvpn_config_new();
    fds[0].fd = udp_socket(&sa);
    mqvpn_config_set_listen(cfg, "127.0.0.1", ntohs(sa.sin_port));
    mqvpn_config_set_subnet(cfg, "10.8.0.0/24");
    mqvpn_config_set_tls_cert(cfg, argv[1], argv[2]);
    mqvpn_config_set_auth_key(cfg, "test");
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_scheduler(cfg, MQVPN_SCHED_WLB);
    mqvpn_server_callbacks_t sc = MQVPN_SERVER_CALLBACKS_INIT;
    sc.tun_output = packet_out;
    sc.tunnel_config_ready = config_ready;
    mqvpn_server_t *s = mqvpn_server_new(cfg, &sc, NULL);
    mqvpn_config_free(cfg);
    if (!s || mqvpn_bind_posix_server_new(fds[0].fd, &o, &sctx) != 0
        || mqvpn_server_set_transport(s, mqvpn_bind_posix_server_ops(), sctx, (struct sockaddr *)&sa, sizeof(sa)) != 0
        || mqvpn_server_start(s) != 0)
    {
        fprintf(stderr, "no server\n");
        return 1;
    }

    cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", ntohs(sa.sin_port));
    mqvpn_config_set_auth_key(cfg, "test");
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_scheduler(cfg, MQVPN_SCHED_WLB);
    mqvpn_client_callbacks_t cc = MQVPN_CLIENT_CALLBACKS_INIT;
    cc.tun_output = packet_out;
    cc.tunnel_config_ready = config_ready;
    mqvpn_client_t *c = mqvpn_client_new(cfg, &cc, &ready);
    mqvpn_config_free(cfg);
    if (!c) return 1;
    mqvpn_client_set_server_addr(c, (struct sockaddr *)&sa, sizeof(sa));
    mqvpn_path_handle_t h[2];
    for (int i = 0; i < 2; i++) {
        mqvpn_path_desc_t d = {.struct_size = sizeof(d)};
        mqvpn_add_path_outcome_t oc;
        fds[1 + i].fd = udp_socket(&la);
        memcpy(d.local_addr, &la, sizeof(la));
        d.local_addr_len = sizeof(la);
        snprintf(d.iface, sizeof(d.iface), "%s", i ? "bluetooth" : "wifi");
        d.flags = i ? MQVPN_PATH_FLAG_BACKUP : 0;
        if (mqvpn_bind_posix_path_new(fds[1 + i].fd, &o, &pctx[i]) != 0) return 1;
        h[i] = mqvpn_client_add_path(c, &d, mqvpn_bind_posix_path_ops(), pctx[i], &oc);
    }
    if (mqvpn_client_connect(c) != 0) return 1;

    int on = 0;
    double t0 = now(), next = 0;
    uint64_t tx0 = 0, rx0 = 0, tx, rx;
    while (now() - t0 < 45) {
        for (int i = 0; i < 3; i++) fds[i].events = POLLIN;
        poll(fds, 3, 5);
        if (fds[0].revents & POLLIN) mqvpn_bind_posix_server_drain(sctx, s, 256);
        for (int i = 0; i < 2; i++)
            if (fds[1 + i].revents & POLLIN) mqvpn_bind_posix_path_drain(pctx[i], c, h[i], 256);
        mqvpn_server_tick(s);
        mqvpn_client_tick(c);
        if (ready && !on) {
            mqvpn_client_set_tun_active(c, 1, -1);
            on = 1;
        }
        if (on && now() >= next) {
            next = now() + 0.02;
            say(c);
        }
        if (!tx0 && now() - t0 >= 5) bluetooth_bytes(c, &tx0, &rx0);
    }
    bluetooth_bytes(c, &tx, &rx);
    printf("Bluetooth in 40 s next to a call: %llu bytes sent, %llu received\n", (unsigned long long)(tx - tx0),
           (unsigned long long)(rx - rx0));
    if (!tx0 || !rx0) return fprintf(stderr, "FAILED: the Bluetooth line never came up\n"), 1;
    if (tx == tx0 || rx == rx0) return fprintf(stderr, "FAILED: no keep-alive\n"), 1;
    /* the call is 400 KB */
    if (tx - tx0 > 20000) return fprintf(stderr, "FAILED: the call used it\n"), 1;
    return 0;
}
