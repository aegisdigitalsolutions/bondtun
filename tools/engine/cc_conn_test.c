/* Tests for cc_conn.c (one phone's own BBR numbers on the server), against
 * the patched xquic (tools/engine-patches.sh 5 and 13). Built by CI after
 * the engine:
 *   cc -I$ENG/third_party/xquic -I$ENG/third_party/xquic/include \
 *      tools/engine/cc_conn_test.c libxquic-static.a libssl.a libcrypto.a ...
 */
#include <stdio.h>
#include <string.h>
#include "src/transport/xqc_conn.h"
#include "src/common/xqc_memory_pool.h"

int xqc_bondtun_conn_set_cc(xqc_connection_t *conn, const char *text, size_t text_len,
                            char *report, size_t report_len);
int xqc_bondtun_cc_describe(char *buf, size_t len);
void xqc_bondtun_cc_load(const void *p);
void xqc_bondtun_cc_forget(const void *p);
int xqc_bondtun_bbr_set(const char *name, double value);
int xqc_bondtun_bbr_get(const char *name, double *value);
void xqc_bondtun_bbr_reset(void);
int xqc_bondtun_bbr2_set(const char *name, double value);
void xqc_bondtun_bbr2_reset(void);
int xqc_bondtun_bbr_index(const char *name);
void xqc_bondtun_bbr_save(double *out);
extern float xqc_bbr_cwnd_gain;

static int failures;
#define CHECK(c, ...) \
    do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static int near(double a, double b) { return a - b < 1e-4 && b - a < 1e-4; }

static xqc_connection_t *
fake_conn(void)
{
    static xqc_connection_t c[2];
    static int n;
    xqc_connection_t *x = &c[n++];
    memset(x, 0, sizeof *x);
    x->conn_pool = xqc_create_pool(4096);
    return x;
}

int
main(void)
{
    char rep[512], buf[2048];
    double v;

    /* the server's own number (bondtun.conf) */
    CHECK(xqc_bondtun_bbr_set("cwnd-gain", 2) == 0, "server cwnd-gain");

    /* a phone's set: used, unknown and impossible ones reported */
    xqc_connection_t *a = fake_conn(), *b = fake_conn();
    const char *hdr = "bbr.cwnd-gain=5;bbr.startup-gain=40;bbr.no-such=1;bbr.full-rounds=0;bbr2.cwnd-gain=3;x";
    int used = xqc_bondtun_conn_set_cc(a, hdr, strlen(hdr), rep, sizeof rep);
    CHECK(used == 3, "used %d (%s)", used, rep);
    CHECK(strcmp(rep, "used=3;refused=bbr.no-such:unknown,bbr.full-rounds:impossible,x:unknown") == 0,
          "report %s", rep);
    CHECK(a->bt_cc_knobs != NULL, "attached");

    /* in force only while that connection's congestion control runs */
    xqc_bondtun_cc_load(a->bt_cc_knobs);
    CHECK(near(xqc_bbr_cwnd_gain, 5), "phone a's cwnd-gain in force: %f", xqc_bbr_cwnd_gain);
    xqc_bondtun_cc_load(b->bt_cc_knobs); /* b sent none: the server's */
    CHECK(near(xqc_bbr_cwnd_gain, 2), "b gets the server's: %f", xqc_bbr_cwnd_gain);
    xqc_bondtun_cc_load(a->bt_cc_knobs);

    /* a setter (bondtun-tune, bondtun.conf) changes the server's own, never a's */
    CHECK(xqc_bondtun_bbr_get("cwnd-gain", &v) == 0 && near(v, 2), "get reads the server's: %f", v);
    CHECK(xqc_bondtun_bbr_set("cwnd-gain", 2.5) == 0, "server changes its own");
    xqc_bondtun_cc_load(a->bt_cc_knobs);
    CHECK(near(xqc_bbr_cwnd_gain, 5), "a keeps 5: %f", xqc_bbr_cwnd_gain);
    xqc_bondtun_cc_load(NULL);
    CHECK(near(xqc_bbr_cwnd_gain, 2.5), "server's now 2.5: %f", xqc_bbr_cwnd_gain);

    /* a closing connection's set leaves force */
    xqc_bondtun_cc_load(a->bt_cc_knobs);
    xqc_bondtun_cc_forget(a->bt_cc_knobs);
    CHECK(near(xqc_bbr_cwnd_gain, 2.5), "forget puts the server's back: %f", xqc_bbr_cwnd_gain);

    /* nothing usable: nothing attached */
    used = xqc_bondtun_conn_set_cc(b, "bbr.cwnd-gain=-1", 16, rep, sizeof rep);
    CHECK(used == -1 && b->bt_cc_knobs == NULL, "nothing usable: %d %s", used, rep);
    CHECK(strcmp(rep, "used=0;refused=bbr.cwnd-gain:impossible") == 0, "report %s", rep);

    /* the phone's side: only what its profile set */
    xqc_bondtun_bbr_reset();
    xqc_bondtun_bbr2_reset();
    CHECK(xqc_bondtun_cc_describe(buf, sizeof buf) == 0 && buf[0] == '\0', "nothing set: %s", buf);
    CHECK(xqc_bondtun_bbr_set("cwnd-gain", 7) == 0 && xqc_bondtun_bbr2_set("drain-gain", 0.5) == 0, "set");
    int n = xqc_bondtun_cc_describe(buf, sizeof buf);
    CHECK(n > 0 && strcmp(buf, "bbr2.drain-gain=0.5;bbr.cwnd-gain=7;") == 0, "describe %s", buf);
    /* and what it says reads back the same on a server */
    used = xqc_bondtun_conn_set_cc(b, buf, (size_t)n, rep, sizeof rep);
    CHECK(used == 2 && strcmp(rep, "used=2;refused=") == 0, "round trip %d %s", used, rep);

    printf(failures ? "cc conn tests: %d failed\n" : "cc conn tests: all passed\n", failures);
    return failures ? 1 : 0;
}
