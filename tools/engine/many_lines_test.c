/* Lines coming and going on one real connection (tools/engine-patches.sh
 * section 22): a server and a client over loopback, whose second line is
 * taken away and added again. Stock, the 129th never comes up.
 *   many_lines_test CERT KEY */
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

#define LINES 300 /* past stock's 128, and past the 256 it allows at one time */

typedef struct {
    int fd;
    void *ctx;
    mqvpn_path_handle_t h;
} line_t;

static mqvpn_server_t *s;
static mqvpn_client_t *c;
static void *server_ctx;
static line_t line[2] = {{.fd = -1}, {.fd = -1}};
static int ready;

static double
now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void
die(const char *what)
{
    fprintf(stderr, "FAILED: %s\n", what);
    exit(1);
}

static int
udp_socket(struct sockaddr_in *a)
{
    socklen_t n = sizeof(*a);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    memset(a, 0, sizeof(*a));
    a->sin_family = AF_INET;
    a->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)a, sizeof(*a)) != 0) die("bind");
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
    (void)info;
    if (ctx) ready = 1; /* the client's */
}

static void
closed(mqvpn_error_t reason, void *ctx)
{
    (void)reason;
    (void)ctx;
    ready = 0;
}

static void
line_up(int i, const char *name)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    mqvpn_path_desc_t d = {.struct_size = sizeof(d)};
    mqvpn_add_path_outcome_t oc;
    struct sockaddr_in la;
    line[i].fd = udp_socket(&la);
    memcpy(d.local_addr, &la, sizeof(la));
    d.local_addr_len = sizeof(la);
    snprintf(d.iface, sizeof(d.iface), "%s", name);
    if (mqvpn_bind_posix_path_new(line[i].fd, &o, &line[i].ctx) != 0) die("no line");
    line[i].h = mqvpn_client_add_path(c, &d, mqvpn_bind_posix_path_ops(), line[i].ctx, &oc);
}

static int
working(void)
{
    mqvpn_path_info_t p[8];
    int n = 0, k = 0;
    mqvpn_client_get_paths(c, p, 8, &n);
    for (int i = 0; i < n; i++) k += p[i].status == MQVPN_PATH_ACTIVE;
    return k;
}

/* Runs both ends for the seconds, or until that many lines work. */
static void
run(double seconds, int lines)
{
    double t0 = now();
    while (now() - t0 < seconds && !(lines && working() >= lines)) {
        struct pollfd f = {.fd = line[0].fd, .events = POLLIN};
        poll(&f, 1, 1);
        mqvpn_bind_posix_server_drain(server_ctx, s, 256);
        mqvpn_server_tick(s);
        for (int i = 0; i < 2; i++) {
            if (line[i].fd >= 0) mqvpn_bind_posix_path_drain(line[i].ctx, c, line[i].h, 256);
        }
        mqvpn_client_tick(c);
    }
}

int
main(int argc, char **argv)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    struct sockaddr_in at;
    if (argc != 3) die("usage: many_lines_test CERT KEY");

    int fd = udp_socket(&at);
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_listen(cfg, "127.0.0.1", ntohs(at.sin_port));
    mqvpn_config_set_subnet(cfg, "10.8.0.0/24");
    mqvpn_config_set_tls_cert(cfg, argv[1], argv[2]);
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_server_callbacks_t sc = MQVPN_SERVER_CALLBACKS_INIT;
    sc.tun_output = packet_out;
    sc.tunnel_config_ready = config_ready;
    s = mqvpn_server_new(cfg, &sc, NULL);
    mqvpn_config_free(cfg);
    if (!s || mqvpn_bind_posix_server_new(fd, &o, &server_ctx) != 0 ||
        mqvpn_server_set_transport(s, mqvpn_bind_posix_server_ops(), server_ctx, (struct sockaddr *)&at,
                                   sizeof(at)) != 0 ||
        mqvpn_server_start(s) != 0)
        die("no server");

    cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", ntohs(at.sin_port));
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_client_callbacks_t cc = MQVPN_CLIENT_CALLBACKS_INIT;
    cc.tun_output = packet_out;
    cc.tunnel_config_ready = config_ready;
    cc.tunnel_closed = closed;
    c = mqvpn_client_new(cfg, &cc, &ready);
    mqvpn_config_free(cfg);
    if (!c) die("no client");
    mqvpn_client_set_server_addr(c, (struct sockaddr *)&at, sizeof(at));
    line_up(0, "wifi");
    if (mqvpn_client_connect(c) != 0) die("connect");
    run(2, 0);
    if (!ready) die("not connected");
    mqvpn_client_set_tun_active(c, 1, -1);
    run(1, 0);

    for (int k = 1; k <= LINES; k++) {
        line_up(1, "cell");
        run(3, 2);
        if (working() < 2) {
            fprintf(stderr, "FAILED: line %d never came up\n", k);
            return 1;
        }
        mqvpn_client_remove_path(c, line[1].h);
        run(0.05, 0);
        mqvpn_client_on_platform_path_released(c, line[1].h);
        close(line[1].fd);
        line[1].fd = -1;
        run(0.02, 0);
    }
    if (!ready) die("the connection was lost");
    printf("many lines: %d came and went on one connection\n", LINES);
    mqvpn_client_disconnect(c);
    return 0;
}
