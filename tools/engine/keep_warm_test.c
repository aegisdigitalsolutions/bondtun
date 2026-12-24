/* Tests for keep_warm.c (which lines get a PING, and when the timer looks
 * again), built alone with made-up lines:
 * cc -std=c11 -Wall -Wextra -Werror. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

typedef uint64_t xqc_usec_t;
typedef struct xqc_list_head_s { struct xqc_list_head_s *next; } xqc_list_head_t;
typedef struct {
    uint32_t ctl_bytes_in_flight, ctl_pto_count;
    xqc_usec_t ctl_last_inflight_pkt_sent_time;
} xqc_send_ctl_t;
typedef struct { xqc_list_head_t path_list; xqc_send_ctl_t *path_send_ctl; int path_state, quiet, pings; } xqc_path_ctx_t;
typedef struct { xqc_list_head_t conn_paths_list; int conn_state, enable_multipath, conn_flag; xqc_usec_t bt_ping_due; } xqc_connection_t;
#define xqc_list_entry(p, t, m) ((t *)((char *)(p) - offsetof(t, m)))
#define xqc_list_for_each_safe(p, n, h) \
    for (p = (h)->next, n = p ? p->next : NULL; p; p = n, n = p ? p->next : NULL)
#define xqc_min(a, b) ((a) < (b) ? (a) : (b))
#define xqc_max(a, b) ((a) > (b) ? (a) : (b))
enum { XQC_PATH_STATE_ACTIVE = 1, XQC_CONN_STATE_ESTABED = 1, XQC_CONN_FLAG_PING = 1 };
#define XQC_PNS_APP_DATA 0
#define XQC_PATH_SPECIFIED_BY_PQP 0
#define XQC_PING_TIMEOUT 15000
#define xqc_path_is_quiet_standby(p) ((p)->quiet)
#define xqc_path_send_ping_to_probe(p, a, b) ((void)(a), (void)(b), (p)->pings++)
#include "keep_warm.c"

static int failures;
#define CHECK(c) do { if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)
#define MS 1000ULL

int
main(void)
{
    xqc_send_ctl_t ctl[2] = {{0, 0, 0}, {0, 0, 0}};
    xqc_path_ctx_t p[2] = {{{&p[1].path_list}, &ctl[0], 1, 0, 0}, {{NULL}, &ctl[1], 1, 0, 0}};
    xqc_connection_t c = {{&p[0].path_list}, 1, 1, 0, 0};
    xqc_usec_t t = 100000 * MS;

    /* off: the stock keepalive, nothing else */
    CHECK(xqc_bt_ping_timer(&c, t) == 15000 && c.conn_flag == 1 && !p[0].pings);
    c.conn_flag = 0;

    xqc_bondtun_set_keep_warm(1000);
    /* one line quiet for a second, the other for 0.4 s: one PING, back in 0.6 s */
    ctl[0].ctl_last_inflight_pkt_sent_time = t - 1000 * MS;
    ctl[1].ctl_last_inflight_pkt_sent_time = t - 400 * MS;
    CHECK(xqc_bt_ping_timer(&c, t) == 600);
    CHECK(p[0].pings == 1 && p[1].pings == 0);

    /* waiting for an answer, or already timing out: left alone, so the timer
     * that finds a dead line isn't held off */
    ctl[0].ctl_bytes_in_flight = 40;
    ctl[1].ctl_pto_count = 1;
    CHECK(xqc_bt_ping_timer(&c, t + 5000 * MS) == 1000);
    CHECK(p[0].pings == 1 && p[1].pings == 0);
    ctl[0].ctl_bytes_in_flight = ctl[1].ctl_pto_count = 0;

    /* a line set to backup, or closing: left alone */
    p[0].quiet = 1;
    p[1].path_state = 2;
    (void)xqc_bt_ping_timer(&c, t + 6000 * MS);
    CHECK(p[0].pings == 1 && p[1].pings == 0);

    /* the 15 s keepalive still goes out on time, once */
    c.conn_flag = 0;
    (void)xqc_bt_ping_timer(&c, t + 14999 * MS);
    CHECK(c.conn_flag == 0);
    (void)xqc_bt_ping_timer(&c, t + 15000 * MS);
    CHECK(c.conn_flag == 1);
    c.conn_flag = 0;
    (void)xqc_bt_ping_timer(&c, t + 16000 * MS);
    CHECK(c.conn_flag == 0);

    printf(failures ? "%d failed\n" : "keep_warm: all passed\n", failures);
    return failures != 0;
}
