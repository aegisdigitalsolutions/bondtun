/* A call's home line (tools/engine-patches.sh section 17): what counts as a
 * call, that it stays on its line until the line dies, and that everything
 * else keeps off that line while it runs. Runs the engine's scheduler in the
 * engine's own test fixture (xquic tests/unittest/xqc_wlb_test.c: a fake
 * clock, made-up lines), against the library the server is built from. */
#include "tests/unittest/xqc_wlb_test.c"

#include <CUnit/Basic.h>

#include "call_kind.c"

uint64_t xqc_bondtun_call_path(xqc_connection_t *conn, int audio, uint64_t prefer);
void xqc_bondtun_call_heard(xqc_connection_t *conn, int audio);
void xqc_bondtun_call_off(xqc_connection_t *conn);

#define NONE UINT64_MAX
#define WINDOW (64 * 1024)

/* A call for ms, 50 packets a second, asking for line prefer: how many went on
 * line want. */
static int
talk(wlb_test_fixture_t *f, int ms, uint64_t prefer, uint64_t want)
{
    int n = 0;
    for (int t = 0; t < ms; t += 20) {
        wlb_test_clock_advance(20000);
        n += xqc_bondtun_call_path(&f->conn, 1, prefer) == want;
    }
    return n;
}

/* The same with other traffic beside it: how much of that landed on line on.
 * 40 flows (pinned), loose datagrams and stream data. */
static int
others_on(wlb_test_fixture_t *f, int ms, uint64_t prefer, uint64_t on)
{
    int n = 0;
    for (int t = 0; t < ms; t += 20) {
        wlb_test_clock_advance(20000);
        if (prefer != NONE) (void)xqc_bondtun_call_path(&f->conn, 1, prefer);
        for (uint32_t h = 0x1000; h < 0x1028; h++) n += wlb_test_invoke(f, h) == on;
        n += wlb_test_invoke_unpinned(f) == on;
        n += wlb_test_invoke_stream(f) == on;
    }
    return n;
}

static void
two_lines(wlb_test_fixture_t *f)
{
    wlb_test_setup(f);
    f->conn.conn_type = XQC_CONN_TYPE_CLIENT;
    wlb_test_add_path(f, 0, 20000, WINDOW, 0);
    wlb_test_add_path(f, 1, 40000, WINDOW, 0);
}

/* The call takes the line the setting names, not the fastest, and keeps it
 * through loss that used to move it. */
static void
stays_on_its_line(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    CU_ASSERT_EQUAL(xqc_bondtun_call_path(&f.conn, 0, 1), 1);
    CU_ASSERT_EQUAL(talk(&f, 2000, 1, 1), 100);
    f.send_ctls[1].ctl_bytes_in_flight = WINDOW; /* full: still its line */
    CU_ASSERT_EQUAL(talk(&f, 2000, 1, 1), 100);
    CU_ASSERT_EQUAL(talk(&f, 2000, 0, 1), 100); /* the setting's line appears: not mid-call */
    wlb_test_teardown(&f);
}

/* No such line: the one with the least delay. */
static void
falls_back_to_least_delay(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    CU_ASSERT_EQUAL(talk(&f, 1000, NONE, 0), 50);
    CU_ASSERT_EQUAL(talk(&f, 1000, 7, 0), 50);
    wlb_test_teardown(&f);
}

/* Its line goes silent, or goes away: the call moves at once, and not back
 * while it lasts. The next call starts on the chosen line again. */
static void
moves_once_when_its_line_dies(void)
{
    for (int gone = 0; gone < 2; gone++) {
        wlb_test_fixture_t f;
        two_lines(&f);
        CU_ASSERT_EQUAL(talk(&f, 2000, 1, 1), 100);
        if (gone) wlb_test_detach_path(&f.paths[1]);
        else f.send_ctls[1].ctl_pto_count = 3;
        CU_ASSERT_EQUAL(talk(&f, 2000, 1, 0), 100);
        if (gone) wlb_test_reattach_path(&f, &f.paths[1]);
        else f.send_ctls[1].ctl_pto_count = 0;
        CU_ASSERT_EQUAL(talk(&f, 5000, 1, 0), 250);
        wlb_test_clock_advance(4000000);
        CU_ASSERT_EQUAL(talk(&f, 1000, 1, 1), 50);
        wlb_test_teardown(&f);
    }
}

/* talk(), with the call's packets counted on line 1, loss1 percent of them
 * lost, and the data's on line 0, loss0 percent of them. */
static int
talk_lossy(wlb_test_fixture_t *f, int ms, unsigned loss1, unsigned loss0, uint64_t want)
{
    int n = 0;
    for (int t = 0; t < ms; t += 1000) {
        n += talk(f, 1000, 1, want);
        f->send_ctls[1].ctl_dgram_send_count += 50;
        f->send_ctls[1].ctl_lost_dgram_cnt += loss1 / 2;
        f->send_ctls[0].ctl_dgram_send_count += 1000;
        f->send_ctls[0].ctl_lost_dgram_cnt += loss0 * 10;
    }
    return n;
}

/* Its line still answers but can barely send (a third lost, or over a second of
 * delay): the call leaves within 4 s, stays away, and the data may still use
 * both lines, since the bad one is no place to send it all. The next call
 * doesn't start there either; one minutes later does. */
static void
leaves_a_line_too_bad(void)
{
    for (int slow = 0; slow < 2; slow++) {
        wlb_test_fixture_t f;
        two_lines(&f);
        CU_ASSERT_EQUAL(talk_lossy(&f, 5000, 0, 0, 1), 250);
        if (slow) f.send_ctls[1].ctl_srtt = 1500000;
        CU_ASSERT_EQUAL(talk_lossy(&f, 1000, slow ? 0 : 34, 0, 1), 50);
        (void)talk_lossy(&f, 3000, slow ? 0 : 34, 0, 1);
        CU_ASSERT_EQUAL(talk_lossy(&f, 1000, slow ? 0 : 34, 0, 0), 50);
        CU_ASSERT(others_on(&f, 1000, 1, 0) > 0);
        f.send_ctls[1].ctl_srtt = 40000;
        CU_ASSERT_EQUAL(talk_lossy(&f, 5000, 0, 0, 0), 250);
        wlb_test_clock_advance(10000000);
        CU_ASSERT_EQUAL(talk_lossy(&f, 1000, 0, 0, 0), 50);
        wlb_test_clock_advance(400000000);
        CU_ASSERT_EQUAL(talk_lossy(&f, 1000, 0, 0, 1), 50);
        wlb_test_teardown(&f);
    }
}

/* Loss that stock moved a call for, a bad second, or a bad line with no better
 * one: it stays. */
static void
stays_through_a_bad_moment(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    CU_ASSERT_EQUAL(talk_lossy(&f, 10000, 8, 0, 1), 500);
    CU_ASSERT_EQUAL(talk_lossy(&f, 1000, 40, 0, 1), 50);
    CU_ASSERT_EQUAL(talk_lossy(&f, 5000, 0, 0, 1), 250);
    CU_ASSERT_EQUAL(talk_lossy(&f, 5000, 40, 30, 1), 250);
    wlb_test_teardown(&f);
}

/* While it runs, nothing else is on its line: not flows that ran there, not
 * loose datagrams or streams, not even with the other line full. Acks may. */
static void
others_keep_off(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    CU_ASSERT(others_on(&f, 2000, NONE, 0) > 500);
    (void)talk(&f, 200, 0, 0);
    CU_ASSERT_EQUAL(others_on(&f, 5000, 0, 0), 0);
    CU_ASSERT_EQUAL(others_on(&f, 1000, 0, 1), 50 * 42);
    f.send_ctls[1].ctl_bytes_in_flight = WINDOW; /* full, for a moment */
    CU_ASSERT_EQUAL(others_on(&f, 1000, 0, 0), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_control(&f), 0);
    f.send_ctls[1].ctl_bytes_in_flight = 0;
    wlb_test_teardown(&f);
}

/* The download side (the server sends, the phone's audio comes in on line 0):
 * line 0 is good for home Mbit/s and line 1 for other. The call runs for ms with
 * data beside it, line 1 passing on moves Mbit/s, full or not. How much of the
 * data is on line 0 in the last second. */
static int
call_beside(wlb_test_fixture_t *f, int server, int home, int other, int moves, int full, int ms)
{
    two_lines(f);
    f->conn.conn_type = server ? XQC_CONN_TYPE_SERVER : XQC_CONN_TYPE_CLIENT;
    f->cong_states[0].bandwidth_Bps = (uint32_t)home * 125000;
    f->cong_states[1].bandwidth_Bps = (uint32_t)other * 125000;
    f->send_ctls[1].ctl_bytes_in_flight = full ? WINDOW : 0;
    f->conn.bt_dgram_rx_path = 0;
    int n = 0;
    for (int t = 0; t < ms; t += 20) {
        if (server) xqc_bondtun_call_heard(&f->conn, 1);
        f->send_ctls[1].ctl_delivered += (uint64_t)moves * 125000 / 50;
        int on0 = others_on(f, 20, server ? NONE : 0, 0);
        if (t >= ms - 1000) n += on0;
    }
    return n;
}

/* A call never costs the phone its speed: with only a weak line beside the
 * call's, the data stays where the call is. */
static void
a_weak_line_is_not_enough(void)
{
    static const struct { int server, home, other, moves, full; int shares; } want[] = {
        {1, 200, 150, 150, 1, 0}, /* a good line: the data goes there, busy or not */
        {1, 200, 150, 5, 0, 0},   /* and little data is no sign of a weak one */
        {1, 200, 2, 2, 1, 1},     /* known to be weak as the call begins */
        {1, 200, 150, 2, 1, 1},   /* it looked good and isn't */
        {1, 1, 1, 2, 1, 1},       /* nothing was going on as the call began */
        {1, 1, 1, 60, 1, 0},
        {0, 10, 5, 5, 1, 0},      /* uploads: 2 Mbit/s is enough to keep the audio clear */
        {0, 10, 1, 1, 1, 1},
        {0, 10, 5, 0, 1, 1},      /* it stopped passing anything on */
    };
    for (size_t i = 0; i < sizeof(want) / sizeof(want[0]); i++) {
        wlb_test_fixture_t f;
        int n = call_beside(&f, want[i].server, want[i].home, want[i].other, want[i].moves, want[i].full, 6000);
        printf(" [%d]", n);
        CU_ASSERT_EQUAL(n > 0, want[i].shares);
        /* the call itself stays put either way */
        CU_ASSERT_EQUAL(xqc_bondtun_call_path(&f.conn, 1, want[i].server ? NONE : 0), 0);
        wlb_test_teardown(&f);
    }
}

/* Sharing holds for that call only: the next one is looked at afresh. */
static void
each_call_is_judged_afresh(void)
{
    wlb_test_fixture_t f;
    CU_ASSERT(call_beside(&f, 1, 200, 2, 2, 1, 2000) > 0);
    f.cong_states[1].bandwidth_Bps = 150 * 125000;
    f.send_ctls[1].ctl_bytes_in_flight = 0;
    int same = 0, next = 0;
    for (int t = 0; t < 1000; t += 20) {
        xqc_bondtun_call_heard(&f.conn, 1);
        same += others_on(&f, 20, NONE, 0);
    }
    CU_ASSERT(same > 0);
    wlb_test_clock_advance(4000000);
    (void)others_on(&f, 20, NONE, 0);
    for (int t = 0; t < 2000; t += 20) {
        xqc_bondtun_call_heard(&f.conn, 1);
        int n = others_on(&f, 20, NONE, 0);
        if (t >= 1000) next += n;
    }
    CU_ASSERT_EQUAL(next, 0);
    wlb_test_teardown(&f);
}

/* After it, data uses the line again. */
static void
data_returns_after(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    (void)others_on(&f, 1000, NONE, 0);
    (void)others_on(&f, 3000, 0, 0);
    wlb_test_clock_advance(3000000);
    (void)others_on(&f, 1500, NONE, 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    /* a new flow may start there, and a heavy one that was moved off returns */
    int back = 0;
    for (uint32_t h = 0x9000; h < 0x9020; h++) back += wlb_test_invoke(&f, h) == 0;
    CU_ASSERT(back > 0);
    wlb_test_teardown(&f);
}

/* A heavy download pushed off by the call goes back to its line after it. */
static void
heavy_flow_returns(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    uint32_t h = 0x12340000u;
    do { h++; (void)wlb_test_invoke(&f, h); } while (wlb_test_invoke(&f, h) != 0);
    for (int t = 0; t < 3000; t += 20) {
        wlb_test_clock_advance(20000);
        (void)xqc_bondtun_call_path(&f.conn, 1, 0);
        for (int i = 0; i < 20; i++) (void)wlb_test_invoke(&f, h);
    }
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, h), 1);
    for (int t = 0; t < 6000; t += 20) {
        wlb_test_clock_advance(20000);
        for (int i = 0; i < 20; i++) (void)wlb_test_invoke(&f, h);
    }
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, h), 0);
    wlb_test_teardown(&f);
}

/* Only one line: the call and the data share it. */
static void
one_line_is_shared(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    (void)talk(&f, 1000, 0, 0);
    f.send_ctls[1].ctl_pto_count = 3;
    CU_ASSERT_EQUAL(others_on(&f, 1000, 0, 0), 50 * 42);
    wlb_test_teardown(&f);
}

/* A few packets that only look like audio, or signalling alone, keep nothing
 * off any line. */
static void
no_call_holds_nothing(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    (void)talk(&f, 100, 0, 0);
    for (int i = 0; i < 50; i++) (void)xqc_bondtun_call_path(&f.conn, 0, 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
}

/* The server: the call's line is the one the phone's audio comes in on. A
 * stray copy on another line doesn't move it; the audio moving does. */
static void
server_follows_the_phone(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    f.conn.bt_dgram_rx_path = 0;
    xqc_bondtun_call_heard(&f.conn, 0);
    for (int i = 0; i < 50; i++) {
        wlb_test_clock_advance(20000);
        f.conn.bt_dgram_rx_path = 1;
        xqc_bondtun_call_heard(&f.conn, 1);
        f.conn.bt_dgram_rx_path = 0;
        if (i > 0 && i % 10 == 0) xqc_bondtun_call_heard(&f.conn, 1);
        CU_ASSERT_EQUAL(xqc_bondtun_call_path(&f.conn, 1, NONE), 1);
    }
    CU_ASSERT_EQUAL(others_on(&f, 100, NONE, 1), 0);
    int on0 = 0;
    for (int i = 0; i < 50; i++) { /* the phone moved to line 0 */
        wlb_test_clock_advance(20000);
        f.conn.bt_dgram_rx_path = 0;
        xqc_bondtun_call_heard(&f.conn, 1);
        on0 += xqc_bondtun_call_path(&f.conn, 1, NONE) == 0;
    }
    CU_ASSERT(on0 >= 34);
    wlb_test_teardown(&f);
}

/* call-line = off: no line is named for a call, and nothing keeps off any. */
static void
off_holds_nothing(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    xqc_bondtun_call_off(&f.conn);
    CU_ASSERT_EQUAL(talk(&f, 2000, 0, NONE), 100);
    CU_ASSERT_EQUAL(xqc_bondtun_call_path(&f.conn, 0, 0), NONE);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
}

/* Bluetooth internet is a backup line: it is no place to push all the data to,
 * so with one real line beside it the call and the data share that one. */
static void
a_backup_line_is_not_another_line(void)
{
    wlb_test_fixture_t f;
    two_lines(&f);
    f.paths[0].parent_conn = f.paths[1].parent_conn = &f.conn;
    f.paths[1].app_path_status = XQC_APP_PATH_STATUS_STANDBY;
    CU_ASSERT_EQUAL(talk(&f, 1000, NONE, 0), 50);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
}

/* ---- what is a call's ---- */

static int
kind(int v6, int proto, int sport, int dport, int b0, int b1, int payload)
{
    uint8_t p[2000] = {0};
    int off = v6 ? 40 : 20;
    p[0] = v6 ? 0x60 : 0x45;
    p[v6 ? 6 : 9] = (uint8_t)proto;
    p[off] = (uint8_t)(sport >> 8), p[off + 1] = (uint8_t)sport;
    p[off + 2] = (uint8_t)(dport >> 8), p[off + 3] = (uint8_t)dport;
    p[off + 8] = (uint8_t)b0, p[off + 9] = (uint8_t)b1;
    return bt_call_kind(p, (size_t)(off + 8 + payload));
}

static void
knows_a_call(void)
{
    for (int v6 = 0; v6 < 2; v6++) {
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 16384, 0x80, 0, 172), BT_CALL_AUDIO);   /* PCMU */
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 16384, 0x90, 0xef, 90), BT_CALL_AUDIO); /* Opus, marker */
        CU_ASSERT_EQUAL(kind(v6, 17, 49171, 16385, 0x81, 201, 40), BT_CALL_AUDIO);  /* RTCP */
        CU_ASSERT_EQUAL(kind(v6, 17, 5060, 5060, 'I', 'N', 900), BT_CALL_SIGNAL);
        CU_ASSERT_EQUAL(kind(v6, 17, 40000, 5061, 0, 0, 0), BT_CALL_SIGNAL);
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 443, 0xc3, 0, 300), BT_CALL_NONE);     /* QUIC */
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 4433, 0x43, 0, 300), BT_CALL_NONE);
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 53, 0x80, 0, 60), BT_CALL_NONE);       /* DNS */
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 16384, 0x80, 0x60, 1100), BT_CALL_NONE); /* video */
        CU_ASSERT_EQUAL(kind(v6, 17, 49170, 16384, 0x80, 0, 11), BT_CALL_NONE);
        CU_ASSERT_EQUAL(kind(v6, 6, 49170, 5060, 0x80, 0, 172), BT_CALL_NONE);     /* TCP */
    }
    uint8_t frag[60] = {0x45, 0, 0, 60, 0, 1, 0x20, 0, 64, 17};
    CU_ASSERT_EQUAL(bt_call_kind(frag, sizeof(frag)), BT_CALL_NONE);
    CU_ASSERT_EQUAL(bt_call_kind(frag, 3), BT_CALL_NONE);
    CU_ASSERT_EQUAL(bt_call_kind(NULL, 0), BT_CALL_NONE);
}

int
main(void)
{
    CU_initialize_registry();
    CU_pSuite s = CU_add_suite("a call's line", NULL, NULL);
    CU_add_test(s, "it knows a call", knows_a_call);
    CU_add_test(s, "it stays on its line", stays_on_its_line);
    CU_add_test(s, "no such line: the least delay", falls_back_to_least_delay);
    CU_add_test(s, "it moves once when its line dies", moves_once_when_its_line_dies);
    CU_add_test(s, "it leaves a line too bad for a call", leaves_a_line_too_bad);
    CU_add_test(s, "it stays through a bad moment", stays_through_a_bad_moment);
    CU_add_test(s, "other traffic keeps off its line", others_keep_off);
    CU_add_test(s, "a weak line beside it: the data shares the call's", a_weak_line_is_not_enough);
    CU_add_test(s, "each call is judged afresh", each_call_is_judged_afresh);
    CU_add_test(s, "data uses the line after the call", data_returns_after);
    CU_add_test(s, "a download returns after the call", heavy_flow_returns);
    CU_add_test(s, "one line is shared", one_line_is_shared);
    CU_add_test(s, "no call holds nothing back", no_call_holds_nothing);
    CU_add_test(s, "the server follows the phone", server_follows_the_phone);
    CU_add_test(s, "off holds nothing back", off_holds_nothing);
    CU_add_test(s, "a backup line is not another line", a_backup_line_is_not_another_line);
    CU_basic_set_mode(CU_BRM_VERBOSE);
    CU_basic_run_tests();
    unsigned failed = CU_get_number_of_failures();
    CU_cleanup_registry();
    return failed ? 1 : 0;
}
