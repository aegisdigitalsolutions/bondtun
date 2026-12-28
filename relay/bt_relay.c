/* Bondtun line sharing: relay paths (bonding side) and the lender (sharing side).
 * Protocol: see bt_relay.h. Portable POSIX C (Darwin + Linux). */
#include "bt_relay.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#  include <net/if.h>
#endif
#if defined(__linux__)
#  include <net/if.h>
#endif

#define BT_MAX_DGRAM 2048

static uint64_t
now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

/* ─────────────────────────── bonding side ─────────────────────────── */

static pthread_mutex_t g_name_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_name[BT_NAME_MAX + 1];

void
bt_relay_set_name(const char *name)
{
    pthread_mutex_lock(&g_name_mu);
    snprintf(g_name, sizeof(g_name), "%s", name ? name : "");
    pthread_mutex_unlock(&g_name_mu);
}

/* Writes "who" (at most 1 + BT_NAME_MAX bytes) and returns its length. */
static size_t
put_name(uint8_t *out)
{
    pthread_mutex_lock(&g_name_mu);
    size_t n = strlen(g_name);
    out[0] = (uint8_t)n;
    memcpy(out + 1, g_name, n);
    pthread_mutex_unlock(&g_name_mu);
    return n ? n + 1 : 0;
}

typedef struct {
    int fd;
    struct sockaddr_storage relay;
    socklen_t relay_len;
    struct sockaddr_storage target;
    socklen_t target_len;
    uint8_t uplink;
    uint8_t token[8];
    bt_relay_status_t st;
} relay_path_t;

int
bt_relay_path_new(int fd, const struct sockaddr *relay, socklen_t relay_len,
                  const struct sockaddr *target, socklen_t target_len, uint8_t uplink,
                  const uint8_t token[8], void **out_ctx)
{
    if (fd < 0 || !relay || !target || !token || !out_ctx || uplink >= BT_UPLINKS ||
        relay_len > sizeof(struct sockaddr_storage) ||
        target_len > sizeof(struct sockaddr_storage) ||
        (target->sa_family != AF_INET && target->sa_family != AF_INET6))
        return MQVPN_ERR_INVALID_ARG;
    relay_path_t *p = calloc(1, sizeof(*p));
    if (!p) return MQVPN_ERR_NO_MEMORY;
    p->fd = fd;
    memcpy(&p->relay, relay, relay_len);
    p->relay_len = relay_len;
    memcpy(&p->target, target, target_len);
    p->target_len = target_len;
    p->uplink = uplink;
    memcpy(p->token, token, 8);
    p->st.last_status = -1;
    *out_ctx = p;
    return MQVPN_OK;
}

static int
relay_send(void *vctx, const mqvpn_datagram_t *bufs, unsigned n, const struct sockaddr *peer,
           socklen_t peer_len)
{
    (void)peer;
    (void)peer_len; /* the lender knows the target from the hello */
    relay_path_t *p = (relay_path_t *)vctx;
    if (!p) return MQVPN_TX_FAILED;
    uint8_t buf[BT_MAX_DGRAM];
    unsigned sent = 0;
    for (unsigned i = 0; i < n; i++) {
        if (bufs[i].len + 1 > sizeof(buf)) {
            if (sent == 0) return MQVPN_TX_FAILED;
            break;
        }
        buf[0] = BT_DATA_MAGIC;
        memcpy(buf + 1, bufs[i].data, bufs[i].len);
        ssize_t r = sendto(p->fd, buf, bufs[i].len + 1, 0, (struct sockaddr *)&p->relay,
                           p->relay_len);
        if (r < 0) {
            if (sent > 0) break;
            return (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS)
                       ? MQVPN_TX_WOULD_BLOCK
                       : MQVPN_TX_FAILED;
        }
        sent++;
        p->st.tx_datagrams++;
        p->st.tx_bytes += bufs[i].len;
    }
    return (int)sent;
}

static int
relay_get_stats(void *vctx, mqvpn_transport_stats_t *out)
{
    relay_path_t *p = (relay_path_t *)vctx;
    if (!p) return MQVPN_ERR_INVALID_ARG;
    out->tx_sends = p->st.tx_datagrams;
    out->tx_datagrams = p->st.tx_datagrams;
    return MQVPN_OK;
}

void
bt_relay_path_free(void *ctx)
{
    free(ctx);
}

const mqvpn_path_ops_t *
bt_relay_path_ops(void)
{
    static const mqvpn_path_ops_t ops = {
        .struct_size = sizeof(mqvpn_path_ops_t),
        .send = relay_send,
        .get_stats = relay_get_stats,
        .release = bt_relay_path_free,
    };
    return &ops;
}

int
bt_relay_path_hello(void *ctx)
{
    relay_path_t *p = (relay_path_t *)ctx;
    if (!p) return -1;
    uint8_t m[3 + 8 + 2 + 16 + 2 + 1 + BT_NAME_MAX];
    size_t n = 0;
    m[n++] = 0x00;
    m[n++] = 'H';
    m[n++] = BT_RELAY_VER;
    memcpy(m + n, p->token, 8);
    n += 8;
    m[n++] = p->uplink;
    if (p->target.ss_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)&p->target;
        m[n++] = 4;
        memcpy(m + n, &a->sin_addr, 4);
        n += 4;
        memcpy(m + n, &a->sin_port, 2); /* already big-endian */
        n += 2;
    } else {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)&p->target;
        m[n++] = 6;
        memcpy(m + n, &a->sin6_addr, 16);
        n += 16;
        memcpy(m + n, &a->sin6_port, 2);
        n += 2;
    }
    n += put_name(m + n);
    p->st.hello_ms = now_ms();
    return sendto(p->fd, m, n, 0, (struct sockaddr *)&p->relay, p->relay_len) < 0 ? -1 : 0;
}

int
bt_relay_path_drain(void *ctx, mqvpn_client_t *client, mqvpn_path_handle_t handle,
                    const struct sockaddr *peer, socklen_t peer_len, int budget)
{
    relay_path_t *p = (relay_path_t *)ctx;
    if (!p || !client) return -1;
    uint8_t buf[BT_MAX_DGRAM];
    int delivered = 0;
    for (int i = 0; i < budget; i++) {
        struct sockaddr_storage from;
        socklen_t flen = sizeof(from);
        ssize_t r = recvfrom(p->fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
        if (r <= 0) break;
        if (buf[0] == 0x00) {
            if (r >= 5 && buf[1] == 'A' && buf[2] == BT_RELAY_VER && buf[3] == p->uplink) {
                p->st.last_status = buf[4];
                if (buf[4] == BT_ACK_UP) p->st.acked_ms = now_ms();
            }
            continue;
        }
        p->st.rx_datagrams++;
        p->st.rx_bytes += (uint64_t)r;
        if (handle >= 0) {
            mqvpn_client_on_socket_recv(client, handle, buf, (size_t)r, peer, peer_len);
            delivered++;
        }
    }
    return delivered;
}

int
bt_relay_path_set_target(void *ctx, const struct sockaddr *target, socklen_t target_len)
{
    relay_path_t *p = (relay_path_t *)ctx;
    if (!p || !target || target_len > sizeof(p->target) ||
        (target->sa_family != AF_INET && target->sa_family != AF_INET6))
        return -1;
    memset(&p->target, 0, sizeof(p->target));
    memcpy(&p->target, target, target_len);
    p->target_len = target_len;
    return bt_relay_path_hello(p);
}

void
bt_relay_path_status(const void *ctx, bt_relay_status_t *out)
{
    const relay_path_t *p = (const relay_path_t *)ctx;
    if (!p || !out) return;
    *out = p->st;
}

int
bt_relay_probe_send(int fd, const struct sockaddr *addr, socklen_t addr_len,
                    const uint8_t token[8])
{
    uint8_t m[11 + 1 + BT_NAME_MAX] = {0x00, 'P', BT_RELAY_VER};
    memcpy(m + 3, token, 8);
    size_t n = 11 + put_name(m + 11);
    return sendto(fd, m, n, 0, addr, addr_len) < 0 ? -1 : 0;
}

int
bt_relay_parse_offer(const uint8_t *buf, size_t len, uint8_t *uplink_mask, char *name,
                     size_t name_cap)
{
    if (len < 5 || buf[0] != 0x00 || buf[1] != 'O' || buf[2] != BT_RELAY_VER) return 0;
    if (uplink_mask) *uplink_mask = buf[3];
    size_t nl = buf[4];
    if (nl > len - 5) nl = len - 5;
    if (name && name_cap > 0) {
        size_t c = nl < name_cap - 1 ? nl : name_cap - 1;
        memcpy(name, buf + 5, c);
        name[c] = 0;
    }
    return 1;
}

/* ─────────────────────────── lending side ─────────────────────────── */

#define LENDER_MAX_CLIENTS 32
#define LENDER_IDLE_MS 90000
#define LENDER_NOW_MS 10000 /* a borrower says hello every 2 s */

typedef struct {
    int used;
    struct sockaddr_storage client;
    socklen_t client_len;
    struct sockaddr_storage target;
    socklen_t target_len;
    uint8_t uplink;
    int up_fd; /* socket pinned to the uplink, sends to target */
    int who;   /* index in bt_lender_s.b */
    uint64_t last_ms;
} lender_client_t;

struct bt_lender_s {
    bt_lender_opts_t o;
    pthread_t th;
    int stop_pipe[2];
    pthread_mutex_t mu; /* guards o.uplink_*, stats, blocked and b */
    lender_client_t c[LENDER_MAX_CLIENTS];
    bt_lender_stats_t stats;
    char *blocked; /* names, one per line, or NULL */
    struct {
        bt_borrower_t s;
        uint64_t last_ms; /* 0: free */
    } b[LENDER_MAX_CLIENTS];
};

/* The name in a probe or hello, from at on; "" when there is none. */
static void
get_name(const uint8_t *b, size_t n, size_t at, char out[BT_NAME_MAX + 1])
{
    size_t len = at < n ? b[at] : 0;
    if (len > BT_NAME_MAX || at + 1 + len > n || memchr(b + at + 1, 0, len)) len = 0;
    memcpy(out, b + at + 1, len);
    out[len] = 0;
}

static int
is_blocked(bt_lender_t *l, const char *name)
{
    size_t n = strlen(name);
    int hit = 0;
    pthread_mutex_lock(&l->mu);
    for (const char *p = l->blocked; n && p && *p && !hit;) {
        const char *end = strchr(p, '\n');
        size_t len = end ? (size_t)(end - p) : strlen(p);
        hit = len == n && memcmp(p, name, n) == 0;
        p = end ? end + 1 : NULL;
    }
    pthread_mutex_unlock(&l->mu);
    return hit;
}

/* The borrower's row, new or the one it had. */
static int
borrower(bt_lender_t *l, const char *name)
{
    int pick = 0;
    pthread_mutex_lock(&l->mu);
    for (int i = 0; i < LENDER_MAX_CLIENTS; i++) {
        if (l->b[i].last_ms && strcmp(l->b[i].s.name, name) == 0) {
            pick = i;
            break;
        }
        if (l->b[i].last_ms < l->b[pick].last_ms) pick = i;
    }
    if (!l->b[pick].last_ms || strcmp(l->b[pick].s.name, name) != 0) {
        memset(&l->b[pick], 0, sizeof(l->b[pick]));
        snprintf(l->b[pick].s.name, sizeof(l->b[pick].s.name), "%s", name);
    }
    l->b[pick].last_ms = now_ms();
    pthread_mutex_unlock(&l->mu);
    return pick;
}

static int
same_addr(const struct sockaddr_storage *a, const struct sockaddr_storage *b)
{
    if (a->ss_family != b->ss_family) return 0;
    if (a->ss_family == AF_INET) {
        const struct sockaddr_in *x = (const void *)a, *y = (const void *)b;
        return x->sin_port == y->sin_port && x->sin_addr.s_addr == y->sin_addr.s_addr;
    }
    const struct sockaddr_in6 *x = (const void *)a, *y = (const void *)b;
    return x->sin6_port == y->sin6_port &&
           memcmp(&x->sin6_addr, &y->sin6_addr, sizeof(x->sin6_addr)) == 0;
}

static int
uplink_offered(const bt_lender_t *l, int u)
{
    return l->o.uplink_ifindex[u] != 0 || l->o.uplink_ifname[u][0] != 0;
}

static int
pin_socket(int fd, int ifindex, const char *ifname, int family)
{
#if defined(__APPLE__)
    (void)ifname;
    if (ifindex <= 0) return 0;
    unsigned idx = (unsigned)ifindex;
    if (family == AF_INET6)
        return setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &idx, sizeof(idx));
    return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));
#elif defined(__linux__)
    (void)ifindex;
    (void)family;
    if (!ifname || !ifname[0]) return 0;
    return setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, ifname, (socklen_t)strlen(ifname));
#else
    (void)fd; (void)ifindex; (void)ifname; (void)family;
    return 0;
#endif
}

static void
close_client(lender_client_t *c)
{
    if (c->up_fd >= 0) close(c->up_fd);
    memset(c, 0, sizeof(*c));
    c->up_fd = -1;
}

static void
lender_send_ack(bt_lender_t *l, const struct sockaddr_storage *to, socklen_t tolen,
                uint8_t uplink, uint8_t status)
{
    uint8_t m[5] = {0x00, 'A', BT_RELAY_VER, uplink, status};
    sendto(l->o.listen_fd, m, sizeof(m), 0, (const struct sockaddr *)to, tolen);
}

static void
lender_send_offer(bt_lender_t *l, const struct sockaddr_storage *to, socklen_t tolen, int blocked)
{
    uint8_t m[5 + 32];
    uint8_t mask = 0;
    pthread_mutex_lock(&l->mu);
    for (int u = 0; u < BT_UPLINKS; u++)
        if (uplink_offered(l, u)) mask |= (uint8_t)(1u << u);
    size_t nl = strnlen(l->o.name, sizeof(l->o.name));
    pthread_mutex_unlock(&l->mu);
    if (blocked) mask = BT_OFFER_NOT_YOU;
    if (nl > 32) nl = 32;
    m[0] = 0x00;
    m[1] = 'O';
    m[2] = BT_RELAY_VER;
    m[3] = mask;
    m[4] = (uint8_t)nl;
    memcpy(m + 5, l->o.name, nl);
    sendto(l->o.listen_fd, m, 5 + nl, 0, (const struct sockaddr *)to, tolen);
}

static lender_client_t *
find_client(bt_lender_t *l, const struct sockaddr_storage *from)
{
    for (int i = 0; i < LENDER_MAX_CLIENTS; i++)
        if (l->c[i].used && same_addr(&l->c[i].client, from)) return &l->c[i];
    return NULL;
}

static void
handle_hello(bt_lender_t *l, const uint8_t *b, size_t n, const struct sockaddr_storage *from,
             socklen_t flen)
{
    /* 0 'H' ver token[8] uplink fam addr port */
    if (n < 3 + 8 + 2) return;
    uint8_t uplink = b[11];
    if (memcmp(b + 3, l->o.token, 8) != 0) {
        pthread_mutex_lock(&l->mu);
        l->stats.bad_token++;
        pthread_mutex_unlock(&l->mu);
        lender_send_ack(l, from, flen, uplink, BT_ACK_BADTOKEN);
        return;
    }
    if (uplink >= BT_UPLINKS) return;
    struct sockaddr_storage target;
    socklen_t tlen;
    char name[BT_NAME_MAX + 1];
    get_name(b, n, b[12] == 4 ? 19 : 31, name);
    memset(&target, 0, sizeof(target));
    if (b[12] == 4 && n >= 13 + 4 + 2) {
        struct sockaddr_in *a = (struct sockaddr_in *)&target;
        a->sin_family = AF_INET;
        memcpy(&a->sin_addr, b + 13, 4);
        memcpy(&a->sin_port, b + 17, 2);
        tlen = sizeof(*a);
    } else if (b[12] == 6 && n >= 13 + 16 + 2) {
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)&target;
        a->sin6_family = AF_INET6;
        memcpy(&a->sin6_addr, b + 13, 16);
        memcpy(&a->sin6_port, b + 29, 2);
        tlen = sizeof(*a);
    } else {
        return;
    }
#if defined(__APPLE__)
    target.ss_len = (uint8_t)tlen;
#endif
    pthread_mutex_lock(&l->mu);
    int offered = uplink_offered(l, uplink);
    int ifindex = l->o.uplink_ifindex[uplink];
    char ifname[16];
    memcpy(ifname, l->o.uplink_ifname[uplink], sizeof(ifname));
    pthread_mutex_unlock(&l->mu);
    lender_client_t *c = find_client(l, from);
    if (!offered || is_blocked(l, name)) {
        if (c) close_client(c);
        lender_send_ack(l, from, flen, uplink, BT_ACK_DOWN);
        return;
    }
    if (c && (c->uplink != uplink || !same_addr(&c->target, &target))) {
        close_client(c);
        c = NULL;
    }
    if (!c) {
        uint64_t oldest = UINT64_MAX;
        int pick = -1;
        for (int i = 0; i < LENDER_MAX_CLIENTS; i++) {
            if (!l->c[i].used) { pick = i; break; }
            if (l->c[i].last_ms < oldest) { oldest = l->c[i].last_ms; pick = i; }
        }
        c = &l->c[pick];
        if (c->used) close_client(c);
        int fd = socket(target.ss_family, SOCK_DGRAM, 0);
        if (fd < 0) return;
        if (pin_socket(fd, ifindex, ifname, target.ss_family) != 0) {
            close(fd);
            lender_send_ack(l, from, flen, uplink, BT_ACK_DOWN);
            return;
        }
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int bufsz = 4 << 20;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
        if (connect(fd, (struct sockaddr *)&target, tlen) != 0) {
            close(fd);
            lender_send_ack(l, from, flen, uplink, BT_ACK_DOWN);
            return;
        }
        c->used = 1;
        c->up_fd = fd;
        memcpy(&c->client, from, flen);
        c->client_len = flen;
        memcpy(&c->target, &target, tlen);
        c->target_len = tlen;
        c->uplink = uplink;
        pthread_mutex_lock(&l->mu);
        l->stats.clients++;
        pthread_mutex_unlock(&l->mu);
    }
    c->last_ms = now_ms();
    c->who = borrower(l, name);
    lender_send_ack(l, from, flen, uplink, BT_ACK_UP);
}

static void
handle_from_client(bt_lender_t *l, uint8_t *b, size_t n, const struct sockaddr_storage *from,
                   socklen_t flen)
{
    if (n == 0) return;
    if (b[0] == 0x00) {
        if (n >= 3 && b[2] != BT_RELAY_VER) return;
        if (n >= 11 && b[1] == 'P') {
            char name[BT_NAME_MAX + 1];
            get_name(b, n, 11, name);
            if (memcmp(b + 3, l->o.token, 8) == 0) lender_send_offer(l, from, flen, is_blocked(l, name));
            return;
        }
        if (b[1] == 'H') handle_hello(l, b, n, from, flen);
        return;
    }
    if (b[0] != BT_DATA_MAGIC || n < 2) return;
    lender_client_t *c = find_client(l, from);
    if (!c) {
        pthread_mutex_lock(&l->mu);
        l->stats.unknown_client++;
        pthread_mutex_unlock(&l->mu);
        return;
    }
    c->last_ms = now_ms();
    if (send(c->up_fd, b + 1, n - 1, 0) > 0) {
        pthread_mutex_lock(&l->mu);
        l->stats.up_bytes[c->uplink] += n - 1;
        l->b[c->who].s.up_bytes += n - 1;
        pthread_mutex_unlock(&l->mu);
    }
}

static void *
lender_main(void *arg)
{
    bt_lender_t *l = (bt_lender_t *)arg;
    uint8_t buf[BT_MAX_DGRAM];
    struct pollfd pf[2 + LENDER_MAX_CLIENTS];
    int idx_of[2 + LENDER_MAX_CLIENTS];
    uint64_t last_sweep = now_ms();
    for (;;) {
        int n = 0;
        pf[n].fd = l->stop_pipe[0];
        pf[n].events = POLLIN;
        idx_of[n++] = -2;
        pf[n].fd = l->o.listen_fd;
        pf[n].events = POLLIN;
        idx_of[n++] = -1;
        for (int i = 0; i < LENDER_MAX_CLIENTS; i++) {
            if (!l->c[i].used) continue;
            pf[n].fd = l->c[i].up_fd;
            pf[n].events = POLLIN;
            idx_of[n++] = i;
        }
        int r = poll(pf, (nfds_t)n, 1000);
        if (r < 0 && errno != EINTR) break;
        if (pf[0].revents) break;
        for (int k = 1; k < n && r > 0; k++) {
            if (!(pf[k].revents & (POLLIN | POLLERR))) continue;
            for (int burst = 0; burst < 64; burst++) {
                if (idx_of[k] == -1) {
                    struct sockaddr_storage from;
                    socklen_t flen = sizeof(from);
                    ssize_t m = recvfrom(l->o.listen_fd, buf, sizeof(buf), 0,
                                         (struct sockaddr *)&from, &flen);
                    if (m <= 0) break;
                    handle_from_client(l, buf, (size_t)m, &from, flen);
                } else {
                    lender_client_t *c = &l->c[idx_of[k]];
                    if (!c->used) break;
                    ssize_t m = recv(c->up_fd, buf, sizeof(buf), 0);
                    if (m <= 0) break;
                    if (buf[0] == 0x00) continue; /* never forward something that looks like control */
                    sendto(l->o.listen_fd, buf, (size_t)m, 0, (struct sockaddr *)&c->client,
                           c->client_len);
                    pthread_mutex_lock(&l->mu);
                    l->stats.down_bytes[c->uplink] += (uint64_t)m;
                    l->b[c->who].s.down_bytes += (uint64_t)m;
                    pthread_mutex_unlock(&l->mu);
                }
            }
        }
        uint64_t t = now_ms();
        if (t - last_sweep > 5000) {
            last_sweep = t;
            for (int i = 0; i < LENDER_MAX_CLIENTS; i++)
                if (l->c[i].used && t - l->c[i].last_ms > LENDER_IDLE_MS) close_client(&l->c[i]);
        }
    }
    for (int i = 0; i < LENDER_MAX_CLIENTS; i++)
        if (l->c[i].used) close_client(&l->c[i]);
    return NULL;
}

bt_lender_t *
bt_lender_start(const bt_lender_opts_t *opts)
{
    if (!opts || opts->listen_fd < 0) return NULL;
    bt_lender_t *l = calloc(1, sizeof(*l));
    if (!l) return NULL;
    size_t cp = opts->struct_size < sizeof(l->o) ? opts->struct_size : sizeof(l->o);
    memcpy(&l->o, opts, cp);
    l->o.name[sizeof(l->o.name) - 1] = 0;
    for (int i = 0; i < LENDER_MAX_CLIENTS; i++) l->c[i].up_fd = -1;
    int fl = fcntl(l->o.listen_fd, F_GETFL, 0);
    fcntl(l->o.listen_fd, F_SETFL, fl | O_NONBLOCK);
    if (pipe(l->stop_pipe) != 0) { free(l); return NULL; }
    pthread_mutex_init(&l->mu, NULL);
    if (pthread_create(&l->th, NULL, lender_main, l) != 0) {
        close(l->stop_pipe[0]);
        close(l->stop_pipe[1]);
        pthread_mutex_destroy(&l->mu);
        free(l);
        return NULL;
    }
    return l;
}

void
bt_lender_set_uplink(bt_lender_t *l, int uplink, int ifindex, const char *ifname)
{
    if (!l || uplink < 0 || uplink >= BT_UPLINKS) return;
    pthread_mutex_lock(&l->mu);
    l->o.uplink_ifindex[uplink] = ifindex;
    memset(l->o.uplink_ifname[uplink], 0, sizeof(l->o.uplink_ifname[uplink]));
    if (ifname) strncpy(l->o.uplink_ifname[uplink], ifname, sizeof(l->o.uplink_ifname[uplink]) - 1);
    pthread_mutex_unlock(&l->mu);
}

void
bt_lender_get_stats(bt_lender_t *l, bt_lender_stats_t *out)
{
    if (!l || !out) return;
    pthread_mutex_lock(&l->mu);
    *out = l->stats;
    pthread_mutex_unlock(&l->mu);
}

void
bt_lender_set_blocked(bt_lender_t *l, const char *names)
{
    if (!l) return;
    char *copy = names && *names ? strdup(names) : NULL;
    pthread_mutex_lock(&l->mu);
    char *old = l->blocked;
    l->blocked = copy;
    pthread_mutex_unlock(&l->mu);
    free(old);
}

int
bt_lender_borrowers(bt_lender_t *l, bt_borrower_t *out, int cap)
{
    if (!l || !out) return 0;
    int n = 0;
    uint64_t now = now_ms();
    pthread_mutex_lock(&l->mu);
    for (int i = 0; i < LENDER_MAX_CLIENTS && n < cap; i++)
        if (l->b[i].last_ms && now - l->b[i].last_ms < LENDER_NOW_MS) out[n++] = l->b[i].s;
    pthread_mutex_unlock(&l->mu);
    return n;
}

void
bt_lender_stop(bt_lender_t *l)
{
    if (!l) return;
    ssize_t w = write(l->stop_pipe[1], "x", 1);
    (void)w;
    pthread_join(l->th, NULL);
    close(l->stop_pipe[0]);
    close(l->stop_pipe[1]);
    pthread_mutex_destroy(&l->mu);
    free(l->blocked);
    free(l);
}
