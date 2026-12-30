/* What waits on one line (tools/engine-patches.sh section 23): a server and a
 * client over two slow lines, made here with a rate, a delay and a queue of
 * 1.8 s like a carrier's. One upload of 12 Mbit/s fills one 8 Mbit/s line and
 * the rest goes over the other. Small packets of other apps must not wait
 * behind it, nor the upload get slower.
 * Then someone else (a hotspot device without Bondtun) uploads over the same
 * lines, as TCP does: more until something is dropped. The upload must keep a
 * share; held back for good, it got 0.1 Mbit/s.
 *   line_queue_test CERT KEY */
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
config_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    if (!ctx) return; /* a server's */
    memcpy(my_ip, info->assigned_ip, 4);
    ready = 1;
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

int xqc_bondtun_bbr2_set(const char *name, double value);

#define QUEUED 4096
#define LINE_BPS 8e6
#define QUEUE_SEC 1.8
#define SMALL_FLOWS 8
#define UPLOAD_PORT 6000
#define SMALL_PORT 5000

typedef struct {
    double at;
    int len;
    uint8_t b[1600];
} held_t;

/* One direction of a line. */
typedef struct {
    held_t *q;
    int first, n;
    double bps, busy_until;
} pipe_t;

static struct {
    struct sockaddr_in phone;
    int fd; /* towards the server */
    pipe_t up, down;
    double waited;
    long packets, dropped;
} carrier[2];

static int carriers, phones_fd;
static struct sockaddr_in server_at;
static int measuring;
static long upload_bytes, small_n;
static double small_waited, small_worst;

static void
packet_out(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)ctx;
    if (!measuring || len < 36 || pkt[9] != 17) return;
    int port = pkt[20] << 8 | pkt[21];
    double sent;
    memcpy(&sent, pkt + 28, sizeof(sent));
    if (port == UPLOAD_PORT) {
        upload_bytes += (long)len;
        return;
    }
    double took = now() - sent;
    small_n++;
    small_waited += took;
    if (took > small_worst) small_worst = took;
}

static void
pipe_in(pipe_t *p, const uint8_t *b, int len, int i, int up)
{
    double t = now();
    if (p->busy_until < t) p->busy_until = t;
    double wait = p->busy_until - t;
    if (measuring && up) {
        carrier[i].waited += wait;
        carrier[i].packets++;
    }
    if (wait > QUEUE_SEC || p->n == QUEUED) {
        if (measuring) carrier[i].dropped++;
        return;
    }
    p->busy_until += len * 8 / p->bps;
    held_t *h = &p->q[(p->first + p->n++) % QUEUED];
    h->at = p->busy_until + 0.01;
    h->len = len;
    memcpy(h->b, b, (size_t)len);
}

/* The other sender on each line: its window, and how much of it is on the way.
 * Its packets take room in the line and go nowhere. */
#define OTHERS 0xFF
static int others;
static struct {
    double window, cut;
    int out;
} other[2] = {{.window = 10}, {.window = 10}};

static void
others_send(void)
{
    uint8_t z[1200] = {OTHERS};
    double t = now();
    for (int i = 0; others && i < carriers; i++) {
        for (int k = 0; k < 20 && other[i].out < (int)other[i].window; k++) {
            int before = carrier[i].up.n;
            pipe_in(&carrier[i].up, z, sizeof(z), i, 0);
            if (carrier[i].up.n > before) {
                other[i].out++;
                continue;
            }
            if (t > other[i].cut) { /* dropped: 30% less, once a round trip */
                other[i].window = other[i].window * 0.7 < 4 ? 4 : other[i].window * 0.7;
                other[i].cut = t + QUEUE_SEC;
            }
            break;
        }
    }
}

static void
pipe_out(pipe_t *p, int fd, const struct sockaddr_in *to)
{
    for (double t = now(); p->n > 0 && p->q[p->first].at <= t; p->n--) {
        held_t *h = &p->q[p->first];
        if (h->b[0] == OTHERS && h->len == 1200) {
            int i = p == &carrier[1].up;
            other[i].out--;
            other[i].window += 4 / other[i].window;
        } else {
            sendto(fd, h->b, (size_t)h->len, 0, (const struct sockaddr *)to, sizeof(*to));
        }
        p->first = (p->first + 1) % QUEUED;
    }
}

static void
carry(void)
{
    uint8_t b[1600];
    ssize_t n;
    struct sockaddr_in from;
    socklen_t l = sizeof(from);
    while ((n = recvfrom(phones_fd, b, sizeof(b), 0, (struct sockaddr *)&from, &l)) > 0) {
        int i = 0;
        while (i < carriers && carrier[i].phone.sin_port != from.sin_port) i++;
        if (i == carriers) {
            if (i == 2) die("a third line");
            struct sockaddr_in any;
            carriers++;
            carrier[i].phone = from;
            carrier[i].fd = udp_socket(&any);
            carrier[i].up = (pipe_t){.q = malloc(QUEUED * sizeof(held_t)), .bps = LINE_BPS};
            carrier[i].down = (pipe_t){.q = malloc(QUEUED * sizeof(held_t)), .bps = 100e6};
        }
        pipe_in(&carrier[i].up, b, (int)n, i, 1);
    }
    for (int i = 0; i < carriers; i++) {
        while ((n = recv(carrier[i].fd, b, sizeof(b), 0)) > 0) pipe_in(&carrier[i].down, b, (int)n, i, 0);
        pipe_out(&carrier[i].up, carrier[i].fd, &server_at);
        pipe_out(&carrier[i].down, phones_fd, &carrier[i].phone);
    }
}

/* A UDP packet from an app, with the time in it. */
static void
app_sends(int port, int len)
{
    uint8_t p[1300] = {0x45, 0, (uint8_t)(len >> 8), (uint8_t)len, 0, 0, 0x40, 0, 64, 17};
    memcpy(p + 12, my_ip, 4);
    memcpy(p + 16, (uint8_t[]){10, 8, 0, 1}, 4);
    unsigned sum = 0;
    for (int i = 0; i < 20; i += 2) sum += (unsigned)(p[i] << 8 | p[i + 1]);
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    p[10] = (uint8_t)(~sum >> 8);
    p[11] = (uint8_t)~sum;
    p[20] = (uint8_t)(port >> 8);
    p[21] = (uint8_t)port;
    p[22] = 0x20;
    p[24] = (uint8_t)((len - 20) >> 8);
    p[25] = (uint8_t)(len - 20);
    double t = now();
    memcpy(p + 28, &t, sizeof(t));
    mqvpn_client_on_tun_packet(c, p, (size_t)len);
}

static void
run(double seconds, double upload_bps)
{
    double t0 = now(), next_upload = t0, next_small = t0;
    for (double t = t0; t - t0 < seconds; t = now()) {
        carry();
        others_send();
        mqvpn_bind_posix_server_drain(server_ctx, s, 256);
        mqvpn_server_tick(s);
        for (int i = 0; i < 2; i++) {
            if (line[i].fd >= 0) mqvpn_bind_posix_path_drain(line[i].ctx, c, line[i].h, 256);
        }
        mqvpn_client_tick(c);
        for (int k = 0; upload_bps > 0 && k < 20 && next_upload < t; k++) {
            app_sends(UPLOAD_PORT, 1200);
            next_upload += 1200 * 8 / upload_bps;
        }
        if (ready && next_small < t) {
            for (int k = 0; k < SMALL_FLOWS; k++) app_sends(SMALL_PORT + k, 100);
            next_small += 0.05;
        }
        nanosleep(&(struct timespec){.tv_nsec = 100000}, NULL);
    }
}

int
main(int argc, char **argv)
{
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    struct sockaddr_in phones_at;
    if (argc != 3 && argc != 4) die("usage: line_queue_test CERT KEY [max-queue-ms]");
    if (argc == 4 && xqc_bondtun_bbr2_set("max-queue-ms", atof(argv[3])) != 0) die("max-queue-ms refused");

    int fd = udp_socket(&server_at);
    phones_fd = udp_socket(&phones_at);
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_listen(cfg, "127.0.0.1", ntohs(server_at.sin_port));
    mqvpn_config_set_subnet(cfg, "10.8.0.0/24");
    mqvpn_config_set_tls_cert(cfg, argv[1], argv[2]);
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_server_callbacks_t sc = MQVPN_SERVER_CALLBACKS_INIT;
    sc.tun_output = packet_out;
    sc.tunnel_config_ready = config_ready;
    s = mqvpn_server_new(cfg, &sc, NULL);
    mqvpn_config_free(cfg);
    if (!s || mqvpn_bind_posix_server_new(fd, &o, &server_ctx) != 0 ||
        mqvpn_server_set_transport(s, mqvpn_bind_posix_server_ops(), server_ctx, (struct sockaddr *)&server_at,
                                   sizeof(server_at)) != 0 ||
        mqvpn_server_start(s) != 0)
        die("no server");

    cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", ntohs(phones_at.sin_port));
    mqvpn_config_set_auth_key(cfg, "key");
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_scheduler(cfg, MQVPN_SCHED_WLB_UDP_PIN);
    mqvpn_client_callbacks_t cc = MQVPN_CLIENT_CALLBACKS_INIT;
    cc.tun_output = packet_out;
    cc.tunnel_config_ready = config_ready;
    cc.tunnel_closed = closed;
    c = mqvpn_client_new(cfg, &cc, &ready);
    mqvpn_config_free(cfg);
    if (!c) die("no client");
    mqvpn_client_set_server_addr(c, (struct sockaddr *)&phones_at, sizeof(phones_at));
    line_up(0, "wifi");
    if (mqvpn_client_connect(c) != 0) die("connect");
    run(1.5, 0);
    if (!ready) die("not connected");
    mqvpn_client_set_tun_active(c, 1, -1);
    line_up(1, "cell");
    run(2, 0);

    run(8, 12e6);
    measuring = 1;
    run(12, 12e6);
    measuring = 0;
    if (!ready || carriers != 2 || small_n == 0) die("nothing measured");

    double worst_line = 0, mbps = (double)upload_bytes * 8 / 12e6, small = small_waited / (double)small_n;
    long dropped = 0;
    for (int i = 0; i < 2; i++) {
        double w = carrier[i].packets ? carrier[i].waited / (double)carrier[i].packets : 0;
        if (w > worst_line) worst_line = w;
        dropped += carrier[i].dropped;
    }
    printf("line queue: %.0f ms on the fuller line, %ld dropped; upload %.1f Mbit/s; "
           "other apps %.0f ms, at worst %.0f\n",
           worst_line * 1e3, dropped, mbps, small * 1e3, small_worst * 1e3);
    if (worst_line > 0.3) die("too much waits on one line");
    if (small > 0.3) die("other apps wait behind the upload");
    if (dropped) die("a line overflowed");
    if (mbps < 10.5) die("the upload got slower");

    others = 1;
    run(20, 12e6);
    upload_bytes = 0;
    measuring = 1;
    run(15, 12e6);
    measuring = 0;
    mbps = (double)upload_bytes * 8 / 15e6;
    printf("line queue, shared with someone else's upload: %.1f of 16 Mbit/s\n", mbps);
    if (!ready || mbps < 1.5) die("someone else's upload took the lines");
    mqvpn_client_disconnect(c);
    return 0;
}
