/* The Bluetooth line (tools/engine-patches.sh section 15): next to a line that
 * works it carries only what the phone uploads in the TCP lane. No calls, no
 * other traffic, nothing from the server. Alone, it carries everything. Runs
 * the engine's scheduler in the engine's own test fixture, as
 * line_return_test.c does. */
#include "tests/unittest/xqc_wlb_test.c"

#include <CUnit/Basic.h>

#define CALL 0x5A5A0001u /* a call's audio, placed by flow */

/* Line 0: a normal line. Line 1: Bluetooth, and faster than line 0, so that
 * the engine would like it best if it could. */
static xqc_path_ctx_t *
setup(wlb_test_fixture_t *f, xqc_conn_type_t end)
{
    wlb_test_setup(f);
    f->conn.conn_type = end;
    wlb_test_add_path(f, 0, 40000, 64 * 1024, 0)->parent_conn = &f->conn;
    xqc_path_ctx_t *bt = wlb_test_add_path(f, 1, 10000, 64 * 1024, 0);
    bt->parent_conn = &f->conn;
    bt->app_path_status = XQC_APP_PATH_STATUS_STANDBY;
    return bt;
}

/* 10 s of a call placed by flow, a new flow every 20 ms, and a call sent
 * packet by packet: how many left on path want. */
static int
calls_on(wlb_test_fixture_t *f, uint64_t want)
{
    static uint32_t next = 0x1000;
    int n = 0;
    for (int i = 0; i < 500; i++) {
        wlb_test_clock_advance(20000);
        n += wlb_test_invoke(f, CALL) == want;
        n += wlb_test_invoke(f, next++) == want;
        n += wlb_test_invoke_unpinned(f) == want;
    }
    return n;
}

static void
calls_stay_off_it(void)
{
    wlb_test_fixture_t f;
    setup(&f, XQC_CONN_TYPE_CLIENT);
    CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
    /* not even while the other line is full: they wait, as without it */
    f.send_ctls[0].ctl_bytes_in_flight = 64 * 1024;
    CU_ASSERT_EQUAL(calls_on(&f, 1), 0);
    wlb_test_teardown(&f);
}

static void
uploads_use_it(void)
{
    wlb_test_fixture_t f;
    setup(&f, XQC_CONN_TYPE_CLIENT);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    f.send_ctls[1].ctl_bytes_in_flight = 64 * 1024;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
}

static void
the_server_sends_nothing_on_it(void)
{
    wlb_test_fixture_t f;
    setup(&f, XQC_CONN_TYPE_SERVER);
    CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_control(&f), 0);
    f.send_ctls[0].ctl_bytes_in_flight = 64 * 1024;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), UINT64_MAX);
    wlb_test_teardown(&f);
}

/* The other line dies (three timeouts in a row): everything moves to
 * Bluetooth, from both ends, and leaves it once the line is back. */
static void
it_carries_all_when_alone(void)
{
    for (int end = XQC_CONN_TYPE_CLIENT; end <= XQC_CONN_TYPE_SERVER; end++) {
        wlb_test_fixture_t f;
        setup(&f, end);
        CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
        f.send_ctls[0].ctl_pto_count = 3;
        CU_ASSERT_EQUAL(calls_on(&f, 1), 1500);
        CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
        f.send_ctls[0].ctl_pto_count = 0;
        CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
        wlb_test_teardown(&f);
    }
}

/* It comes and goes without the running calls or new ones noticing. */
static void
it_comes_and_goes(void)
{
    wlb_test_fixture_t f;
    xqc_path_ctx_t *bt = setup(&f, XQC_CONN_TYPE_CLIENT);
    for (int i = 0; i < 3; i++) {
        CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
        wlb_test_detach_path(bt);
        CU_ASSERT_EQUAL(calls_on(&f, 0), 1500);
        wlb_test_reattach_path(&f, bt);
    }
    wlb_test_teardown(&f);
}

int
main(void)
{
    CU_initialize_registry();
    CU_pSuite s = CU_add_suite("the Bluetooth line", NULL, NULL);
    CU_add_test(s, "calls stay off it", calls_stay_off_it);
    CU_add_test(s, "uploads use it", uploads_use_it);
    CU_add_test(s, "the server sends nothing on it", the_server_sends_nothing_on_it);
    CU_add_test(s, "it carries all when alone", it_carries_all_when_alone);
    CU_add_test(s, "it comes and goes", it_comes_and_goes);
    CU_basic_set_mode(CU_BRM_VERBOSE);
    CU_basic_run_tests();
    unsigned failed = CU_get_number_of_failures();
    CU_cleanup_registry();
    return failed ? 1 : 0;
}
