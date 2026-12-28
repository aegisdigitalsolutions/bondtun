/* Line priority (tools/engine-patches.sh section 21): the first lines carry
 * what fits and the last ones only the rest, for flows, single packets and
 * streams alike, without leaving a line's room unused; with every line on
 * normal nothing changes. Runs the engine's scheduler in the engine's own test
 * fixture, as line_return_test.c does. */
#include "tests/unittest/xqc_wlb_test.c"

#include <CUnit/Basic.h>

#define ROOM (64 * 1024)

/* tools/engine/line_priority.c */
void xqc_bondtun_set_priorities(xqc_connection_t *conn, const uint64_t *paths, const int8_t *levels, size_t n);

/* Two equal lines; 0 has the lower delay when streams choose. */
static void
setup(wlb_test_fixture_t *f, int8_t zero, int8_t one)
{
    wlb_test_setup(f);
    wlb_test_add_path(f, 0, 20000, ROOM, 0)->parent_conn = &f->conn;
    wlb_test_add_path(f, 1, 21000, ROOM, 0)->parent_conn = &f->conn;
    const uint64_t ids[] = {0, 1};
    const int8_t levels[] = {zero, one};
    xqc_bondtun_set_priorities(&f->conn, ids, levels, zero || one ? 2 : 0);
}

/* Of 2000 packets on their own and 2000 new flows, how many go on line 1, in
 * percent. */
static void
share_of_one(wlb_test_fixture_t *f, int *packets, int *flows)
{
    static uint32_t next = 0x1000;
    int n = 0, m = 0;
    /* both lines deliver the same, which ends their warm-up */
    wlb_test_drain_initial_round(f);
    wlb_test_clock_advance(1000000);
    wlb_test_record_delivery(f, 0, 2 * 1024 * 1024);
    wlb_test_record_delivery(f, 1, 2 * 1024 * 1024);
    for (int i = 0; i < 2000; i++) {
        wlb_test_clock_advance(1000);
        n += wlb_test_invoke_unpinned(f) == 1;
    }
    for (int i = 0; i < 2000; i++) {
        wlb_test_clock_advance(1000);
        uint32_t flow = next++;
        (void)wlb_test_invoke(f, flow);
        m += wlb_test_invoke(f, flow) == 1;
    }
    *packets = n / 20;
    *flows = m / 20;
}

static void
shares_follow_it(void)
{
    static const struct { int8_t zero, one; int from, to; } want[] = {
        {0, 0, 45, 55}, {0, 1, 100, 100}, {0, -1, 0, 0}, {-1, 1, 100, 100}, {1, 1, 45, 55},
    };
    for (size_t i = 0; i < sizeof(want) / sizeof(want[0]); i++) {
        wlb_test_fixture_t f;
        int packets, flows;
        setup(&f, want[i].zero, want[i].one);
        share_of_one(&f, &packets, &flows);
        printf(" [%d:%d packets %d%% flows %d%%]", want[i].zero, want[i].one, packets, flows);
        CU_ASSERT(packets >= want[i].from && packets <= want[i].to);
        CU_ASSERT(flows >= want[i].from && flows <= want[i].to);
        wlb_test_teardown(&f);
    }
}

/* A line that is full never holds data back while another has room. */
static void
no_room_is_wasted(void)
{
    wlb_test_fixture_t f;
    setup(&f, -1, 1);
    f.send_ctls[1].ctl_bytes_in_flight = ROOM;
    for (int i = 0; i < 500; i++) {
        CU_ASSERT_EQUAL_FATAL(wlb_test_invoke_unpinned(&f), 0);
        CU_ASSERT_EQUAL_FATAL(wlb_test_invoke(&f, 0x2000 + (uint32_t)i), 0);
        CU_ASSERT_EQUAL_FATAL(wlb_test_invoke_stream(&f), 0);
    }
    wlb_test_teardown(&f);
}

static void
streams_try_it_first(void)
{
    wlb_test_fixture_t f;
    setup(&f, 0, 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
    setup(&f, 0, 1);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    CU_ASSERT_EQUAL(wlb_test_invoke_control(&f), 0); /* confirmations: the quickest line */
    f.send_ctls[1].ctl_bytes_in_flight = ROOM;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
    setup(&f, -1, 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
}

/* A change moves a download that is already running, once. */
static void
a_change_shows_at_once(void)
{
    wlb_test_fixture_t f;
    int moved = 0;
    setup(&f, 1, -1);
    for (uint32_t h = 0x3000; h < 0x3000 + 100; h++) {
        (void)wlb_test_invoke(&f, h);
    }
    const uint64_t ids[] = {0, 1};
    const int8_t levels[] = {-1, 1};
    xqc_bondtun_set_priorities(&f.conn, ids, levels, 2);
    for (uint32_t h = 0x3000; h < 0x3000 + 100; h++) {
        (void)wlb_test_invoke(&f, h);
        uint64_t at = wlb_test_invoke(&f, h);
        moved += at == 1;
        CU_ASSERT_EQUAL(wlb_test_invoke(&f, h), at);
        xqc_bondtun_set_priorities(&f.conn, ids, levels, 2); /* told again: nothing moves */
        CU_ASSERT_EQUAL(wlb_test_invoke(&f, h), at);
    }
    CU_ASSERT(moved > 60);
    wlb_test_teardown(&f);
}

/* Bluetooth (a backup line, section 15) still comes last, whatever the others are. */
static void
a_backup_line_stays_last(void)
{
    wlb_test_fixture_t f;
    setup(&f, -1, 0);
    f.paths[1].app_path_status = XQC_APP_PATH_STATUS_STANDBY;
    f.conn.conn_type = XQC_CONN_TYPE_CLIENT;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_unpinned(&f), 0);
    f.send_ctls[0].ctl_bytes_in_flight = ROOM;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
}

int
main(void)
{
    CU_initialize_registry();
    CU_pSuite s = CU_add_suite("line priority", NULL, NULL);
    CU_add_test(s, "shares follow it", shares_follow_it);
    CU_add_test(s, "no room is wasted", no_room_is_wasted);
    CU_add_test(s, "streams try it first", streams_try_it_first);
    CU_add_test(s, "a change shows at once", a_change_shows_at_once);
    CU_add_test(s, "a backup line stays last", a_backup_line_stays_last);
    CU_basic_set_mode(CU_BRM_VERBOSE);
    CU_basic_run_tests();
    unsigned failed = CU_get_number_of_failures();
    CU_cleanup_registry();
    return failed ? 1 : 0;
}
