/* Bondtun (tools/android-patches.sh): the S26 reads its TUN on the engine
 * thread. The SDK's own reader moves every packet through two more threads
 * and one JNI call each. Here the reactor polls the TUN with the lines, reads
 * what is waiting in one go (up to a budget per poll, so the lines and the
 * timers get their turn) and hands each packet straight to the core. When the
 * core pushes back (MQVPN_ERR_AGAIN) the packet it refused is held and goes
 * first once it takes packets again, and the TUN is left unread meanwhile, so
 * packets wait in the kernel's TUN queue instead of being dropped here.
 * Pasted into src/platform/android/reactor.c after
 *   #define BT_TUN_READABLE(client)        1 while the core takes TUN packets
 *   #define BT_TUN_FEED(client, pkt, len)  the core's TUN entry, its code back
 *   #define BT_TUN_AGAIN                   the core's backpressure code
 *   #define BT_TUN_LOG(...)                one warning line
 * tools/android/tun_reader_test.c builds it alone. */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

#define BT_TUN_MAX_PACKET 65536

typedef struct {
    int fd;          /* -1: none */
    int failed;      /* a read error stopped it (said once) */
    size_t held_len; /* the packet the core refused, sent first once it takes packets */
    uint8_t held[BT_TUN_MAX_PACKET];
    uint8_t buf[BT_TUN_MAX_PACKET];
} bt_tun_t;

/* fd >= 0: read this TUN from now on, made non-blocking; -1: none. A held
 * packet is dropped: it came from the TUN before. 0, or -1 when the fd can't
 * be made non-blocking (then there is none). */
static int
bt_tun_set(bt_tun_t *t, int fd)
{
    t->fd = -1;
    t->failed = 0;
    t->held_len = 0;
    if (fd < 0) return 0;
    int fl = fcntl(fd, F_GETFL);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    t->fd = fd;
    return 0;
}

/* One packet to the core: 1 handed over (taken, or rejected as the core sees
 * fit), 0 refused for now and held. */
static int
bt_tun_give(bt_tun_t *t, void *client, const uint8_t *pkt, size_t len)
{
    if (BT_TUN_FEED(client, pkt, len) != BT_TUN_AGAIN) return 1;
    if (pkt != t->held) memcpy(t->held, pkt, len);
    t->held_len = len;
    return 0;
}

/* Before poll(): 1 when the TUN belongs in this poll, that is while the core
 * takes packets; the held packet goes first. */
static int
bt_tun_before_poll(bt_tun_t *t, void *client)
{
    if (t->fd < 0 || t->failed || !client || !BT_TUN_READABLE(client)) return 0;
    if (t->held_len) {
        size_t len = t->held_len;
        t->held_len = 0;
        if (!bt_tun_give(t, client, t->held, len)) return 0;
    }
    return 1;
}

/* poll() found the TUN readable: up to budget packets to the core, until the
 * TUN is empty or the core pushes back. Returns the packets handed over. */
static int
bt_tun_drain(bt_tun_t *t, void *client, int budget)
{
    int n = 0;
    if (t->fd < 0 || t->failed || !client || t->held_len) return 0;
    while (n < budget) {
        ssize_t r = read(t->fd, t->buf, sizeof t->buf);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            t->failed = 1;
            BT_TUN_LOG("android-reactor: tun read stopped: %s", strerror(errno));
        }
        if (r <= 0) break;
        if (!bt_tun_give(t, client, t->buf, (size_t)r)) break;
        n++;
    }
    return n;
}
