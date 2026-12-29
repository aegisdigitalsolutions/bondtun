/* A phone keeps its tunnel address across reconnects, so what an app already
 * had open goes on (tools/engine-patches.sh section 24): a real server and
 * two phones over loopback. The first phone's line dies while the server
 * still holds its session; then the server restarts; then it restarts and
 * another phone has taken the address.
 *   keep_address_test CERT KEY */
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

void mqvpn_bondtun_set_dead_after(uint32_t ms);

typedef struct {
    mqvpn_client_t *c;
    int fd, ready, drops, got;
    void *ctx;
    mqvpn_path_handle_t line;
    uint8_t ip[4];
} phone_t;

static mqvpn_server_t *s;
static void *server_ctx;
static int server_fd;
static struct sockaddr_in at;
static char **files;
static phone_t phone[3];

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
to_phone(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)pkt;
    if (len >= 28) ((phone_t *)ctx)->got++;
}

static void
to_internet(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)pkt, (void)len, (void)ctx;
}

static void
phone_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    phone_t *p = ctx;
    memcpy(p->ip, info->assigned_ip, 4);
    p->ready = 1;
}

static void
phone_closed(mqvpn_error_t reason, void *ctx)
{
    (void)reason;
    ((phone_t *)ctx)->ready = 0;
    ((phone_t *)ctx)->drops++;
}

static void
server_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    (void)info, (void)ctx;
}

static void
server_up(void)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_listen(cfg, "127.0.0.1", ntohs(at.sin_port));
    mqvpn_config_set_subnet(cfg, "10.8.0.0/24");
    mqvpn_config_set_tls_cert(cfg, files[1], files[2]);
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_server_callbacks_t sc = MQVPN_SERVER_CALLBACKS_INIT;
    sc.tun_output = to_internet;
    sc.tunnel_config_ready = server_ready;
    s = mqvpn_server_new(cfg, &sc, NULL);
    mqvpn_config_free(cfg);
    if (!s || mqvpn_bind_posix_server_new(server_fd, &o, &server_ctx) != 0 ||
        mqvpn_server_set_transport(s, mqvpn_bind_posix_server_ops(), server_ctx, (struct sockaddr *)&at,
                                   sizeof(at)) != 0 ||
        mqvpn_server_start(s) != 0)
        die("no server");
}

static void
line_up(phone_t *p, const char *name)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    mqvpn_path_desc_t d = {.struct_size = sizeof(d)};
    mqvpn_add_path_outcome_t oc;
    struct sockaddr_in la;
    p->fd = udp_socket(&la);
    memcpy(d.local_addr, &la, sizeof(la));
    d.local_addr_len = sizeof(la);
    snprintf(d.iface, sizeof(d.iface), "%s", name);
    if (mqvpn_bind_posix_path_new(p->fd, &o, &p->ctx) != 0) die("no line");
    p->line = mqvpn_client_add_path(p->c, &d, mqvpn_bind_posix_path_ops(), p->ctx, &oc);
}

static void
phone_up(phone_t *p)
{
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", ntohs(at.sin_port));
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_reconnect(cfg, 1, 1);
    mqvpn_client_callbacks_t cc = MQVPN_CLIENT_CALLBACKS_INIT;
    cc.tun_output = to_phone;
    cc.tunnel_config_ready = phone_ready;
    cc.tunnel_closed = phone_closed;
    p->c = mqvpn_client_new(cfg, &cc, p);
    mqvpn_config_free(cfg);
    if (!p->c) die("no phone");
    mqvpn_client_set_server_addr(p->c, (struct sockaddr *)&at, sizeof(at));
    line_up(p, "wifi");
    if (mqvpn_client_connect(p->c) != 0) die("connect");
}

/* Runs both ends for the seconds, or until the flag is `want`. */
static void
run(double seconds, const int *flag, int want)
{
    double t0 = now();
    while (now() - t0 < seconds && !(flag && *flag == want)) {
        struct pollfd f = {.fd = phone[0].fd, .events = POLLIN};
        poll(&f, 1, 1);
        if (s) {
            mqvpn_bind_posix_server_drain(server_ctx, s, 256);
            mqvpn_server_tick(s);
        }
        for (int i = 0; i < 3; i++) {
            if (!phone[i].c) continue;
            mqvpn_bind_posix_path_drain(phone[i].ctx, phone[i].c, phone[i].line, 256);
            mqvpn_client_tick(phone[i].c);
        }
    }
}

static void
up(phone_t *p, const char *what)
{
    run(15, &p->ready, 1);
    if (!p->ready) die(what);
    mqvpn_client_set_tun_active(p->c, 1, -1);
    run(0.3, NULL, 0);
}

/* A message for that tunnel address comes in from the internet. */
static void
message(const uint8_t to[4])
{
    uint8_t m[60] = {0x45, 0, 0, 60, 0, 0, 0x40, 0, 64, 17, 0, 0, 17, 57, 144, 1};
    memcpy(m + 16, to, 4);
    m[25] = 40;
    unsigned k = 0;
    for (int i = 0; i < 20; i += 2) k += (unsigned)(m[i] << 8 | m[i + 1]);
    while (k >> 16) k = (k & 0xffff) + (k >> 16);
    k = ~k;
    m[10] = (uint8_t)(k >> 8);
    m[11] = (uint8_t)k;
    mqvpn_server_on_tun_packet(s, m, sizeof(m));
}

static void
still_reached(phone_t *p, const uint8_t old[4], const char *when)
{
    printf("%s: 10.8.0.%d, now 10.8.0.%d\n", when, old[3], p->ip[3]);
    p->got = 0;
    message(old);
    run(0.5, &p->got, 1);
    if (memcmp(p->ip, old, 4) != 0 || !p->got) die("a message for the address it had is lost");
}

/* Runs this phone alone (the dead-after check is one per process, as on a
 * real phone) until it gives its connection up. */
static void
gives_up(phone_t *p)
{
    mqvpn_client_t *c[3];
    int d = p->drops;
    for (int i = 0; i < 3; i++) {
        c[i] = phone[i].c;
        if (&phone[i] != p) phone[i].c = NULL;
    }
    run(15, &p->drops, d + 1);
    if (p->drops == d) die("a phone never noticed its connection was dead");
    for (int i = 0; i < 3; i++) phone[i].c = c[i];
}

static void
server_restarts(void)
{
    mqvpn_server_destroy(s);
    s = NULL;
    for (int i = 0; i < 3; i++) {
        if (phone[i].c && phone[i].ready) gives_up(&phone[i]);
    }
}

int
main(int argc, char **argv)
{
    uint8_t a[4], b[4];
    if (argc != 3) die("usage: keep_address_test CERT KEY");
    files = argv;
    server_fd = udp_socket(&at);
    mqvpn_bondtun_set_dead_after(3000);
    server_up();
    phone_up(&phone[0]);
    up(&phone[0], "the first phone didn't connect");
    phone_up(&phone[1]);
    up(&phone[1], "the second phone didn't connect");
    memcpy(a, phone[0].ip, 4);
    memcpy(b, phone[1].ip, 4);
    if (!memcmp(a, b, 4)) die("two phones on one address");
    still_reached(&phone[0], a, "connected");

    /* its line dies: the server doesn't hear of it, and holds the session */
    int dead = phone[0].fd;
    mqvpn_client_remove_path(phone[0].c, phone[0].line);
    run(0.02, NULL, 0);
    mqvpn_client_on_platform_path_released(phone[0].c, phone[0].line);
    close(dead);
    gives_up(&phone[0]);
    line_up(&phone[0], "cell");
    up(&phone[0], "the first phone didn't come back");
    still_reached(&phone[0], a, "after its line died");
    mqvpn_client_info_t info[8];
    int n = 0;
    if (mqvpn_server_get_client_info(s, info, 8, &n) != 0 || n != 2) die("its earlier session is still there");

    /* the server restarts, and the phones come back in the other order */
    server_restarts();
    mqvpn_client_t *later = phone[0].c;
    phone[0].c = NULL;
    server_up();
    up(&phone[1], "the second phone didn't come back");
    phone[0].c = later;
    up(&phone[0], "the first phone didn't come back after the restart");
    still_reached(&phone[0], a, "after a server restart");
    still_reached(&phone[1], b, "after a server restart, the other phone");

    /* another phone is on that address: it keeps it */
    server_restarts();
    phone[0].c = NULL;
    server_up();
    phone_up(&phone[2]);
    up(&phone[2], "the third phone didn't connect");
    if (memcmp(phone[2].ip, a, 4)) die("the third phone isn't on the first one's address");
    phone[0].c = later;
    up(&phone[0], "the first phone didn't come back to a taken address");
    if (!phone[2].ready || !memcmp(phone[0].ip, a, 4)) die("a phone lost its address to another");
    still_reached(&phone[2], a, "a phone whose address another one asked for");
    printf("same address: all passed\n");
    return 0;
}
