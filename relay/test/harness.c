/* Linux test harness for the mqvpn engine + Bondtun line sharing.
 *
 *   harness server  PORT CERT KEY AUTHKEY
 *       libmqvpn server; every inner packet is echoed back (src/dst swapped).
 *   harness lender  PORT TEAMKEY NAME
 *       a lender (bt_lender) offering both uplinks, unpinned.
 *   harness client  AUTHKEY SECS MBPS SCHED [direct:HOST:PORT]... [relay:HOST:PORT:UPLINK:TGTHOST:TGTPORT]...
 *       libmqvpn client; paths are direct sockets or relay paths through a
 *       lender. Offers MBPS of inner UDP for SECS seconds and reports what
 *       came back, per path.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <openssl/sha.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "bt_relay.h"
#include "libmqvpn.h"
#include "mqvpn_bind_posix.h"

static uint64_t
now_us(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static int
udp_socket(const char *host, int port)
{
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, host, &a.sin_addr);
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { perror("bind"); exit(1); }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    int b = 8 << 20;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &b, sizeof(b));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &b, sizeof(b));
    return fd;
}

static struct sockaddr_in
mkaddr(const char *host, int port)
{
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, host, &a.sin_addr);
    return a;
}

static void
token_of(const char *team, uint8_t out[8])
{
    char buf[256];
    snprintf(buf, sizeof(buf), "bondtun-relay|%s", team);
    uint8_t d[32];
    SHA256((const uint8_t *)buf, strlen(buf), d);
    memcpy(out, d, 8);
}

static void
logcb(mqvpn_log_level_t lvl, const char *msg, void *ctx)
{
    (void)ctx;
    if (lvl >= MQVPN_LOG_WARN || getenv("HARNESS_DEBUG")) fprintf(stderr, "[lib %d] %s\n", lvl, msg);
}

/* ───────────── server ───────────── */

static mqvpn_server_t *g_srv;

static uint16_t
csum16(const uint8_t *p, size_t n)
{
    uint32_t s = 0;
    for (size_t i = 0; i + 1 < n; i += 2) s += (uint32_t)(p[i] << 8 | p[i + 1]);
    if (n & 1) s += (uint32_t)(p[n - 1] << 8);
    while (s >> 16) s = (s & 0xffff) + (s >> 16);
    return (uint16_t)~s;
}

static void
srv_tun_output(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)ctx;
    if (len < 28 || (pkt[0] >> 4) != 4) return;
    uint8_t b[2048];
    memcpy(b, pkt, len);
    uint8_t t[4];
    memcpy(t, b + 12, 4);
    memcpy(b + 12, b + 16, 4);
    memcpy(b + 16, t, 4);
    int ihl = (b[0] & 15) * 4;
    uint8_t pt[2];
    memcpy(pt, b + ihl, 2);
    memcpy(b + ihl, b + ihl + 2, 2);
    memcpy(b + ihl + 2, pt, 2);
    b[10] = b[11] = 0;
    uint16_t c = csum16(b, (size_t)ihl);
    b[10] = (uint8_t)(c >> 8);
    b[11] = (uint8_t)c;
    b[ihl + 6] = b[ihl + 7] = 0; /* UDP checksum optional on v4 */
    mqvpn_server_on_tun_packet(g_srv, b, len);
}

static void
srv_cfg_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    (void)info;
    (void)ctx;
}

static int
run_server(int argc, char **argv)
{
    if (argc < 6) return 2;
    int port = atoi(argv[2]);
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_listen(cfg, "127.0.0.1", port);
    mqvpn_config_set_subnet(cfg, "10.8.0.0/24");
    mqvpn_config_set_tls_cert(cfg, argv[3], argv[4]);
    mqvpn_config_set_auth_key(cfg, argv[5]);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_scheduler(cfg, MQVPN_SCHED_WLB);
    mqvpn_config_set_allow_client_scheduler(cfg, 1);
    mqvpn_config_set_log_level(cfg, MQVPN_LOG_INFO);
    mqvpn_server_callbacks_t cbs = MQVPN_SERVER_CALLBACKS_INIT;
    cbs.tun_output = srv_tun_output;
    cbs.tunnel_config_ready = srv_cfg_ready;
    cbs.log = logcb;
    g_srv = mqvpn_server_new(cfg, &cbs, NULL);
    mqvpn_config_free(cfg);
    if (!g_srv) { fprintf(stderr, "server_new failed\n"); return 1; }
    int fd = udp_socket("127.0.0.1", port);
    mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
    void *bctx;
    if (mqvpn_bind_posix_server_new(fd, &o, &bctx) != 0) return 1;
    struct sockaddr_in la = mkaddr("127.0.0.1", port);
    if (mqvpn_server_set_transport(g_srv, mqvpn_bind_posix_server_ops(), bctx,
                                   (struct sockaddr *)&la, sizeof(la)) != 0) {
        fprintf(stderr, "set_transport failed\n");
        return 1;
    }
    if (mqvpn_server_start(g_srv) != 0) { fprintf(stderr, "server_start failed\n"); return 1; }
    fprintf(stderr, "server up on %d\n", port);
    for (;;) {
        mqvpn_interest_t in = {.struct_size = sizeof(in)};
        mqvpn_server_get_interest(g_srv, &in);
        int to = in.next_timer_ms < 0 ? 100 : (in.next_timer_ms > 100 ? 100 : in.next_timer_ms);
        struct pollfd pf = {.fd = fd, .events = POLLIN};
        poll(&pf, 1, to);
        if (pf.revents & POLLIN) mqvpn_bind_posix_server_drain(bctx, g_srv, 256);
        mqvpn_server_tick(g_srv);
    }
}

/* ───────────── lender ───────────── */

static int
run_lender(int argc, char **argv)
{
    if (argc < 5) return 2;
    bt_lender_opts_t o;
    memset(&o, 0, sizeof(o));
    o.struct_size = sizeof(o);
    o.listen_fd = udp_socket("127.0.0.1", atoi(argv[2]));
    token_of(argv[3], o.token);
    snprintf(o.name, sizeof(o.name), "%s", argv[4]);
    /* OFFER=1 -> cellular only, 2 -> wi-fi only, default both (offered, not pinned) */
    int offer = getenv("OFFER") ? atoi(getenv("OFFER")) : 3;
    o.uplink_ifindex[0] = (offer & 1) ? -1 : 0;
    o.uplink_ifindex[1] = (offer & 2) ? -1 : 0;
    bt_lender_t *l = bt_lender_start(&o);
    if (!l) return 1;
    fprintf(stderr, "lender up on %s\n", argv[2]);
    for (;;) {
        sleep(5);
        bt_lender_stats_t st;
        bt_lender_get_stats(l, &st);
        fprintf(stderr, "lender: clients=%llu up=%llu/%llu down=%llu/%llu badtoken=%llu unknown=%llu\n",
                (unsigned long long)st.clients, (unsigned long long)st.up_bytes[0],
                (unsigned long long)st.up_bytes[1], (unsigned long long)st.down_bytes[0],
                (unsigned long long)st.down_bytes[1], (unsigned long long)st.bad_token,
                (unsigned long long)st.unknown_client);
    }
}

/* ───────────── client ───────────── */

typedef struct {
    int fd;
    int relay;
    void *ctx;
    mqvpn_path_handle_t h;
    char name[32];
} cpath_t;

static mqvpn_client_t *g_cli;
static int g_ready;
static uint64_t g_echo_pkts, g_echo_bytes, g_ooo, g_last_seq;
static struct sockaddr_in g_server;

static void
cli_tun_output(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)ctx;
    if (len < 36) return;
    uint64_t seq;
    memcpy(&seq, pkt + 28, 8);
    if (seq < g_last_seq) g_ooo++; else g_last_seq = seq;
    g_echo_pkts++;
    g_echo_bytes += len;
}

static uint8_t g_myip[4];

static void
cli_cfg_ready(const mqvpn_tunnel_info_t *info, void *ctx)
{
    (void)ctx;
    memcpy(g_myip, info->assigned_ip, 4);
    fprintf(stderr, "tunnel ready: ip %u.%u.%u.%u mtu %d\n", info->assigned_ip[0],
            info->assigned_ip[1], info->assigned_ip[2], info->assigned_ip[3], info->mtu);
    g_ready = 1;
}

static void
cli_closed(mqvpn_error_t r, void *ctx)
{
    (void)ctx;
    fprintf(stderr, "tunnel closed: %s\n", mqvpn_error_string(r));
}

static uint64_t
fake_clock(void *ctx)
{
    (void)ctx;
    return now_us();
}

static int
run_client(int argc, char **argv)
{
    if (argc < 6) return 2;
    const char *key = argv[2];
    int secs = atoi(argv[3]);
    double mbps = atof(argv[4]);
    const char *sched = argv[5];
    const char *team = getenv("TEAM") ? getenv("TEAM") : "team";
    uint8_t token[8];
    token_of(team, token);

    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", 1);
    mqvpn_config_set_auth_key(cfg, key);
    mqvpn_config_set_insecure(cfg, 1);
    mqvpn_config_set_multipath(cfg, 1);
    mqvpn_config_set_clock(cfg, fake_clock, NULL);
    mqvpn_config_set_log_level(cfg, MQVPN_LOG_INFO);
    mqvpn_scheduler_t s = MQVPN_SCHED_WLB;
    if (!strcmp(sched, "minrtt")) s = MQVPN_SCHED_MINRTT;
    if (!strcmp(sched, "failover")) s = MQVPN_SCHED_FAILOVER;
    mqvpn_config_set_scheduler(cfg, s);
    mqvpn_config_set_request_server_scheduler(cfg, 1);
    if (getenv("PATH_MTU")) mqvpn_config_set_path_mtu(cfg, atoi(getenv("PATH_MTU")));
    mqvpn_client_callbacks_t cbs = MQVPN_CLIENT_CALLBACKS_INIT;
    cbs.tun_output = cli_tun_output;
    cbs.tunnel_config_ready = cli_cfg_ready;
    cbs.tunnel_closed = cli_closed;
    cbs.log = logcb;
    g_cli = mqvpn_client_new(cfg, &cbs, NULL);
    mqvpn_config_free(cfg);
    if (!g_cli) { fprintf(stderr, "client_new failed\n"); return 1; }

    cpath_t paths[8];
    int np = 0;
    int connected = 0;
    for (int i = 6; i < argc && np < 8; i++) {
        char spec[256];
        snprintf(spec, sizeof(spec), "%s", argv[i]);
        cpath_t *p = &paths[np];
        memset(p, 0, sizeof(*p));
        p->fd = udp_socket("127.0.0.1", 0);
        mqvpn_path_desc_t d = {.struct_size = sizeof(d)};
        struct sockaddr_in la;
        socklen_t ll = sizeof(la);
        getsockname(p->fd, (struct sockaddr *)&la, &ll);
        memcpy(d.local_addr, &la, ll);
        d.local_addr_len = ll;
        mqvpn_add_path_outcome_t oc;
        if (!strncmp(spec, "direct:", 7)) {
            char *h = spec + 7, *c = strchr(h, ':');
            *c = 0;
            if (!connected) g_server = mkaddr(h, atoi(c + 1));
            /* direct paths always go to the configured server address */
            snprintf(p->name, sizeof(p->name), "direct%d", np);
            snprintf(d.iface, sizeof(d.iface), "%s", p->name);
            mqvpn_bind_posix_opts_t o = {.struct_size = sizeof(o)};
            mqvpn_bind_posix_path_new(p->fd, &o, &p->ctx);
            p->h = mqvpn_client_add_path(g_cli, &d, mqvpn_bind_posix_path_ops(), p->ctx, &oc);
        } else if (!strncmp(spec, "relay:", 6)) {
            char *f[5];
            char *q = spec + 6;
            for (int k = 0; k < 5; k++) { f[k] = q; q = strchr(q, ':'); if (q) *q++ = 0; }
            struct sockaddr_in ra = mkaddr(f[0], atoi(f[1]));
            struct sockaddr_in ta = mkaddr(f[3], atoi(f[4]));
            snprintf(p->name, sizeof(p->name), "relay%d-u%s", np, f[2]);
            snprintf(d.iface, sizeof(d.iface), "%s", p->name);
            bt_relay_path_new(p->fd, (struct sockaddr *)&ra, sizeof(ra), (struct sockaddr *)&ta,
                              sizeof(ta), (uint8_t)atoi(f[2]), token, &p->ctx);
            p->relay = 1;
            bt_relay_path_hello(p->ctx);
            p->h = mqvpn_client_add_path(g_cli, &d, bt_relay_path_ops(), p->ctx, &oc);
        } else {
            continue;
        }
        fprintf(stderr, "path %s handle %lld outcome %d\n", p->name, (long long)p->h, oc);
        if (!connected) {
            mqvpn_client_set_server_addr(g_cli, (struct sockaddr *)&g_server, sizeof(g_server));
            if (mqvpn_client_connect(g_cli) != 0) { fprintf(stderr, "connect failed\n"); return 1; }
            connected = 1;
        }
        np++;
    }

    uint64_t t0 = now_us(), tsend = 0, last_hello = now_us(), tun_on = 0;
    uint64_t sent = 0, seq = 0;
    int size = getenv("PKT") ? atoi(getenv("PKT")) : 1200;
    double pps = mbps * 1e6 / 8 / size;
    uint64_t prev_bytes = 0;
    uint64_t next_report = 0;
    for (;;) {
        uint64_t t = now_us();
        if (g_ready && !tun_on) {
            mqvpn_client_set_tun_active(g_cli, 1, -1);
            tun_on = t;
            tsend = t + 1500000; /* let extra paths validate first */
            next_report = tsend + 1000000;
        }
        if (tun_on && t >= tsend) {
            uint64_t want = (uint64_t)((double)(t - tsend) / 1e6 * pps);
            while (sent < want) {
                uint8_t b[1500];
                memset(b, 0, (size_t)size);
                b[0] = 0x45;
                b[2] = (uint8_t)(size >> 8);
                b[3] = (uint8_t)size;
                b[8] = 64;
                b[9] = 17;
                memcpy(b + 12, g_myip, 4);
                b[16] = 1; b[17] = 1; b[18] = 1; b[19] = 1;
                b[20] = 0x9c; b[21] = 0x40; /* sport 40000 */
                b[22] = 0x13; b[23] = 0x88; /* dport 5000 */
                b[24] = (uint8_t)((size - 20) >> 8);
                b[25] = (uint8_t)(size - 20);
                seq++;
                memcpy(b + 28, &seq, 8);
                uint16_t c = csum16(b, 20);
                b[10] = (uint8_t)(c >> 8);
                b[11] = (uint8_t)c;
                if (mqvpn_client_on_tun_packet(g_cli, b, (size_t)size) == MQVPN_ERR_AGAIN) break;
                sent++;
            }
            if (t >= next_report) {
                next_report += 1000000;
                fprintf(stderr, "  t=%2.0fs echoed %6.1f Mbps\n", (double)(t - tsend) / 1e6,
                        (double)(g_echo_bytes - prev_bytes) * 8 / 1e6);
                prev_bytes = g_echo_bytes;
            }
            if (t - tsend > (uint64_t)secs * 1000000u) break;
        }
        if (t - last_hello > 2000000) {
            last_hello = t;
            for (int i = 0; i < np; i++)
                if (paths[i].relay) bt_relay_path_hello(paths[i].ctx);
        }
        if (t - t0 > 30000000u && !g_ready) { fprintf(stderr, "never connected\n"); return 1; }
        struct pollfd pf[8];
        for (int i = 0; i < np; i++) { pf[i].fd = paths[i].fd; pf[i].events = POLLIN; pf[i].revents = 0; }
        mqvpn_interest_t in = {.struct_size = sizeof(in)};
        mqvpn_client_get_interest(g_cli, &in);
        int to = tun_on ? 1 : 20;
        if (in.next_timer_ms >= 0 && in.next_timer_ms < to) to = in.next_timer_ms;
        poll(pf, (nfds_t)np, to);
        for (int i = 0; i < np; i++) {
            if (!(pf[i].revents & POLLIN)) continue;
            if (paths[i].relay)
                bt_relay_path_drain(paths[i].ctx, g_cli, paths[i].h, (struct sockaddr *)&g_server,
                                    sizeof(g_server), 256);
            else
                mqvpn_bind_posix_path_drain(paths[i].ctx, g_cli, paths[i].h, 256);
        }
        mqvpn_client_tick(g_cli);
    }
    usleep(300000);
    for (int k = 0; k < 50; k++) {
        struct pollfd pf[8];
        for (int i = 0; i < np; i++) { pf[i].fd = paths[i].fd; pf[i].events = POLLIN; pf[i].revents = 0; }
        poll(pf, (nfds_t)np, 10);
        for (int i = 0; i < np; i++) {
            if (!(pf[i].revents & POLLIN)) continue;
            if (paths[i].relay)
                bt_relay_path_drain(paths[i].ctx, g_cli, paths[i].h, (struct sockaddr *)&g_server, sizeof(g_server), 256);
            else
                mqvpn_bind_posix_path_drain(paths[i].ctx, g_cli, paths[i].h, 256);
        }
        mqvpn_client_tick(g_cli);
    }
    double dur = (double)secs;
    printf("RESULT sent=%llu echoed=%llu (%.1f%%) avg=%.1f Mbps out_of_order=%llu\n",
           (unsigned long long)sent, (unsigned long long)g_echo_pkts,
           sent ? 100.0 * (double)g_echo_pkts / (double)sent : 0, (double)g_echo_bytes * 8 / 1e6 / dur,
           (unsigned long long)g_ooo);
    mqvpn_path_info_t pi[8];
    int n = 0;
    for (int i = 0; i < 8; i++) pi[i].struct_size = sizeof(pi[i]);
    mqvpn_client_get_paths(g_cli, pi, 8, &n);
    for (int i = 0; i < n; i++)
        printf("PATH %-12s status=%-8s srtt=%dms tx=%llu rx=%llu\n", pi[i].name,
               mqvpn_path_status_string(pi[i].status), pi[i].srtt_ms,
               (unsigned long long)pi[i].bytes_tx, (unsigned long long)pi[i].bytes_rx);
    for (int i = 0; i < np; i++) {
        if (!paths[i].relay) continue;
        bt_relay_status_t st;
        bt_relay_path_status(paths[i].ctx, &st);
        printf("RELAY %s last_status=%d acked=%s tx=%llu rx=%llu\n", paths[i].name, st.last_status,
               st.acked_ms ? "yes" : "no", (unsigned long long)st.tx_datagrams,
               (unsigned long long)st.rx_datagrams);
    }
    fflush(stdout);
    _exit(0);
}

int
main(int argc, char **argv)
{
    signal(SIGPIPE, SIG_IGN);
    if (argc < 2) return 2;
    if (!strcmp(argv[1], "server")) return run_server(argc, argv);
    if (!strcmp(argv[1], "lender")) return run_lender(argc, argv);
    if (!strcmp(argv[1], "client")) return run_client(argc, argv);
    return 2;
}
