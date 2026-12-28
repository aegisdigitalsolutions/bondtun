/* The backup server on real connections (tools/engine-patches.sh section 20):
 * two servers with their own certificate and key, one client. A server that
 * doesn't answer, one whose certificate is refused and one that stops while
 * the tunnel is up: each time the client moves to the other server, with that
 * server's key and pin. Never while connected.
 *   server_switch_test CERT1 KEY1 PIN1 CERT2 KEY2 PIN2 */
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

int mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni, const char *key,
                                int insecure, const char *pin, const struct sockaddr *addr, socklen_t addrlen);

void mqvpn_bondtun_set_dead_after(uint32_t ms);

typedef struct {
    const char *cert, *certkey, *pin, *psk, *subnet;
    struct sockaddr_in at;
    int fd;
    void *ctx;
    mqvpn_server_t *s;
} site_t;

static site_t site[2];
static mqvpn_client_t *c;
static mqvpn_path_handle_t line;
static void *line_ctx;
static int line_fd;
static int ready, turned_away;
static uint8_t my_ip[4];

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
    if (!ctx) return; /* a server's */
    memcpy(my_ip, info->assigned_ip, 4);
    ready = 1;
}

static void
closed(mqvpn_error_t reason, void *ctx)
{
    (void)ctx;
    ready = 0;
    if (reason != MQVPN_ERR_CLOSED) turned_away = (int)reason;
}

static void
server_up(site_t *w)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_listen(cfg, "127.0.0.1", ntohs(w->at.sin_port));
    mqvpn_config_set_subnet(cfg, w->subnet);
    mqvpn_config_set_tls_cert(cfg, w->cert, w->certkey);
    mqvpn_config_set_auth_key(cfg, w->psk);
    mqvpn_server_callbacks_t sc = MQVPN_SERVER_CALLBACKS_INIT;
    sc.tun_output = packet_out;
    sc.tunnel_config_ready = config_ready;
    w->s = mqvpn_server_new(cfg, &sc, NULL);
    mqvpn_config_free(cfg);
    if (!w->s || mqvpn_bind_posix_server_new(w->fd, &o, &w->ctx) != 0 ||
        mqvpn_server_set_transport(w->s, mqvpn_bind_posix_server_ops(), w->ctx, (struct sockaddr *)&w->at,
                                   sizeof(w->at)) != 0 ||
        mqvpn_server_start(w->s) != 0)
        die("no server");
}

static void
client_up(const site_t *w, const char *pin, const char *psk)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    struct sockaddr_in la;
    mqvpn_path_desc_t d = {.struct_size = sizeof(d)};
    mqvpn_add_path_outcome_t oc;
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", ntohs(w->at.sin_port));
    mqvpn_config_set_tls_server_name(cfg, "www.example.com");
    mqvpn_config_set_auth_key(cfg, psk);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_reconnect(cfg, 1, 5);
    if (mqvpn_config_set_server_pin(cfg, pin) != MQVPN_OK) die("pin refused");
    mqvpn_client_callbacks_t cc = MQVPN_CLIENT_CALLBACKS_INIT;
    cc.tun_output = packet_out;
    cc.tunnel_config_ready = config_ready;
    cc.tunnel_closed = closed;
    ready = turned_away = 0;
    c = mqvpn_client_new(cfg, &cc, &ready);
    mqvpn_config_free(cfg);
    if (!c) die("no client");
    mqvpn_client_set_server_addr(c, (const struct sockaddr *)&w->at, sizeof(w->at));
    line_fd = udp_socket(&la);
    memcpy(d.local_addr, &la, sizeof(la));
    d.local_addr_len = sizeof(la);
    snprintf(d.iface, sizeof(d.iface), "wifi");
    if (mqvpn_bind_posix_path_new(line_fd, &o, &line_ctx) != 0) die("no line");
    line = mqvpn_client_add_path(c, &d, mqvpn_bind_posix_path_ops(), line_ctx, &oc);
    if (mqvpn_client_connect(c) != 0) die("connect");
}

static int
use(const site_t *w)
{
    return mqvpn_bondtun_switch_server(c, "127.0.0.1", ntohs(w->at.sin_port), "www.example.com", w->psk, 0, w->pin,
                                       (const struct sockaddr *)&w->at, sizeof(w->at));
}

/* Runs everything until *flag is set or the seconds are up; the time it took. */
static double
run(double seconds, const int *flag)
{
    double t0 = now();
    while (now() - t0 < seconds && !(flag && *flag)) {
        struct pollfd f = {.fd = line_fd, .events = POLLIN};
        poll(&f, 1, 2);
        for (int i = 0; i < 2; i++) {
            if (!site[i].s) continue;
            mqvpn_bind_posix_server_drain(site[i].ctx, site[i].s, 256);
            mqvpn_server_tick(site[i].s);
        }
        mqvpn_bind_posix_path_drain(line_ctx, c, line, 256);
        mqvpn_client_tick(c);
    }
    return now() - t0;
}

static void
on_server(int which, double within, const char *what)
{
    double took = run(within, &ready);
    if (!ready) die(what);
    if (my_ip[1] != 8 + which) die("connected to the wrong server");
    mqvpn_client_set_tun_active(c, 1, -1);
    if (mqvpn_client_get_state(c) != MQVPN_STATE_ESTABLISHED) die("not established");
    printf("%s: %.1f s\n", what, took);
}

int
main(int argc, char **argv)
{
    if (argc != 7) return 2;
    for (int i = 0; i < 2; i++) {
        site[i].cert = argv[1 + 3 * i];
        site[i].certkey = argv[2 + 3 * i];
        site[i].pin = argv[3 + 3 * i];
        site[i].psk = i ? "second" : "first";
        site[i].subnet = i ? "10.9.0.0/24" : "10.8.0.0/24";
        site[i].fd = udp_socket(&site[i].at);
    }

    mqvpn_bondtun_set_dead_after(20000);

    /* the first one is down: nothing answers on its port */
    server_up(&site[1]);
    client_up(&site[0], site[0].pin, site[0].psk);
    run(3, &ready);
    if (ready) die("connected to nothing");
    if (use(&site[1]) != 0) die("switch refused while connecting");
    on_server(1, 5, "a start nobody answers, to the backup");
    if (use(&site[0]) != -1) die("switched away from a working tunnel");
    run(1, NULL);
    if (!ready) die("a refused switch hurt the tunnel");

    /* the backup stops, the first one is back */
    server_up(&site[0]);
    mqvpn_server_destroy(site[1].s);
    site[1].s = NULL;
    double t0 = now();
    while (ready && now() - t0 < 40) run(0.1, NULL);
    if (ready) die("never noticed");
    if (mqvpn_client_get_state(c) != MQVPN_STATE_RECONNECTING) die("not reconnecting");
    if (use(&site[0]) != 0) die("switch refused while reconnecting");
    on_server(0, 5, "the backup went away, to the first");
    mqvpn_client_disconnect(c);
    mqvpn_client_destroy(c);

    /* a server that turns the phone away ends a client; a switch right after doesn't let it */
    server_up(&site[1]);
    for (int wrong_key = 0; wrong_key < 2; wrong_key++) {
        client_up(&site[0], site[wrong_key ? 0 : 1].pin, wrong_key ? "wrong" : site[0].psk);
        run(5, &turned_away);
        printf("turned away: %d\n", turned_away);
        if (!turned_away) die("a wrong certificate or key wasn't refused");
        if (use(&site[1]) != 0) die("switch refused after being turned away");
        on_server(1, 5, wrong_key ? "a wrong key, to the backup" : "a wrong certificate, to the backup");
        mqvpn_client_disconnect(c);
        mqvpn_client_destroy(c);
    }
    printf("server switch: all passed\n");
    return 0;
}
