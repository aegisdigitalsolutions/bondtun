/* Upload data and a line that can barely send (tools/engine-patches.sh 16,
 * stuck_upload.c): new data keeps off it, what it already has is sent again on
 * the better line, it is used again once it recovers, and lines that are only
 * busy are left alone. Runs the engine's code in the engine's own test fixture
 * (xquic tests/unittest/xqc_wlb_test.c: a fake clock, made-up lines), against
 * the library the server is built from. */
#include "tests/unittest/xqc_wlb_test.c"

#include <CUnit/Basic.h>

#include "src/transport/xqc_reinjection.h"
#include "src/transport/xqc_send_queue.h"

void xqc_bondtun_set_rescue_uploads(int on);
uint64_t xqc_bondtun_call_path(xqc_connection_t *conn, int audio, uint64_t prefer);

#define MS 1000ULL
#define NONE UINT64_MAX

/* A line whose answers take ms, with room for room more bytes. */
static xqc_path_ctx_t *
line(wlb_test_fixture_t *f, uint64_t id, uint64_t ms, uint32_t room)
{
    xqc_path_ctx_t *p = wlb_test_add_path(f, id, ms * MS, 64 * 1024, 64 * 1024 - room);
    p->path_send_ctl->ctl_latest_rtt = ms * MS;
    p->path_send_ctl->ctl_rttvar = 10 * MS;
    p->path_send_ctl->ctl_first_rtt_sample_time = 1;
    xqc_init_list_head(&p->path_reinj_tmp_buf);
    for (int i = 0; i < XQC_SEND_TYPE_N; i++) {
        xqc_init_list_head(&p->path_schedule_buf[i]);
    }
    return p;
}

static void
phone(wlb_test_fixture_t *f)
{
    wlb_test_setup(f);
    f->conn.conn_type = XQC_CONN_TYPE_CLIENT;
    /* as a real connection has it: its own copy */
    f->conn.conn_settings.scheduler_callback = xqc_wlb_scheduler_cb;
    f->conn.scheduler_callback = &f->conn.conn_settings.scheduler_callback;
}

static void
new_data_waits_for_the_good_line(void)
{
    wlb_test_fixture_t f;
    phone(&f);
    xqc_path_ctx_t *good = line(&f, 0, 500, 0), *weak = line(&f, 1, 5000, 32000);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), NONE);
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, 0), 1); /* only upload data waits */

    /* with nothing on its way it gets one packet, to show how it does */
    weak->path_send_ctl->ctl_bytes_in_flight = 0;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    weak->path_send_ctl->ctl_bytes_in_flight = 1400;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), NONE);

    /* one quick answer and it is in use again */
    weak->path_send_ctl->ctl_latest_rtt = 60 * MS;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    weak->path_send_ctl->ctl_latest_rtt = 5000 * MS;

    /* a good line that stops answering is no reason to wait */
    good->path_state = XQC_PATH_STATE_CLOSED;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
}

static void
busy_lines_share(void)
{
    wlb_test_fixture_t f;
    phone(&f);
    line(&f, 0, 600, 0);
    line(&f, 1, 1200, 32000);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
}

/* A line whose queue stops moving, before its answers show it: 500 KB on their
 * way, and passed bytes of them delivered in a second. */
static uint64_t
pick_after_a_second(uint64_t passed)
{
    wlb_test_fixture_t f;
    phone(&f);
    f.conn.conn_pool = xqc_create_pool(4096);
    f.conn.conn_send_queue = xqc_send_queue_create(&f.conn);
    xqc_path_ctx_t *good = line(&f, 0, 600, 0), *p = line(&f, 1, 1200, 32000);
    p->path_send_ctl->ctl_bytes_in_flight = 500000;
    xqc_bt_rescue_stuck_upload(&f.conn);
    good->path_send_ctl->ctl_delivered += 64 * 1024;
    p->path_send_ctl->ctl_delivered += passed;
    wlb_test_clock_advance(1000 * MS);
    xqc_bt_rescue_stuck_upload(&f.conn);
    p->path_send_ctl->ctl_bytes_in_flight = 1400;
    uint64_t pick = wlb_test_invoke_stream(&f);
    wlb_test_teardown(&f);
    return pick;
}

static void
a_queue_that_stops_shows(void)
{
    CU_ASSERT_EQUAL(pick_after_a_second(400000), 1);
    CU_ASSERT_EQUAL(pick_after_a_second(130000), 1); /* a dip */
    CU_ASSERT_EQUAL(pick_after_a_second(5000), NONE);
    CU_ASSERT_EQUAL(pick_after_a_second(0), NONE);
}

static void
a_server_is_unchanged(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    f.conn.conn_type = XQC_CONN_TYPE_SERVER;
    line(&f, 0, 500, 0);
    line(&f, 1, 5000, 32000);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
}

/* One upload packet that has been on line 1 for ms: how many copies go out on
 * line 0, looked for twice. */
static int
copies(xqc_conn_type_t type, uint64_t line1_ms, uint64_t ms, xqc_frame_type_bit_t frame)
{
    wlb_test_fixture_t f;
    phone(&f);
    f.conn.conn_type = type;
    f.conn.conn_pool = xqc_create_pool(4096);
    f.conn.conn_settings.sndq_packets_used_max = 100;
    f.conn.conn_send_queue = xqc_send_queue_create(&f.conn);
    xqc_path_ctx_t *good = line(&f, 0, 100, 32000);
    line(&f, 1, line1_ms, 0);

    xqc_packet_out_t *po = xqc_packet_out_get(f.conn.conn_send_queue);
    po->po_path_id = 1;
    po->po_frame_types = frame;
    po->po_flag |= XQC_POF_IN_FLIGHT;
    po->po_used_size = 1000;
    po->po_sent_time = xqc_monotonic_timestamp();
    xqc_list_add_tail(&po->po_list,
                      &f.conn.conn_send_queue->sndq_unacked_packets[XQC_PNS_APP_DATA]);
    wlb_test_clock_advance(ms * MS);
    xqc_bt_rescue_stuck_upload(&f.conn);
    xqc_bt_rescue_stuck_upload(&f.conn);

    int n = 0;
    xqc_list_head_t *pos, *next;
    xqc_list_for_each_safe(pos, next, &good->path_schedule_buf[XQC_SEND_TYPE_NORMAL]) {
        n++;
    }
    /* the pool holds the queue; its packets end with the test */
    wlb_test_teardown(&f);
    return n;
}

static void
stuck_data_is_sent_again_once(void)
{
    const xqc_conn_type_t phone_ = XQC_CONN_TYPE_CLIENT;
    CU_ASSERT_EQUAL(copies(phone_, 5000, 200, XQC_FRAME_BIT_STREAM), 1); /* a slow line */
    CU_ASSERT_EQUAL(copies(phone_, 100, 1800, XQC_FRAME_BIT_STREAM), 1); /* went quiet */
    CU_ASSERT_EQUAL(copies(phone_, 1000, 900, XQC_FRAME_BIT_STREAM), 0); /* only busy */
    CU_ASSERT_EQUAL(copies(phone_, 5000, 200, XQC_FRAME_BIT_DATAGRAM), 0); /* a call's */
    CU_ASSERT_EQUAL(copies(XQC_CONN_TYPE_SERVER, 5000, 200, XQC_FRAME_BIT_STREAM), 0);
}

/* rescue-uploads = false: uploads go as they did before. */
static void
off_leaves_uploads_alone(void)
{
    xqc_bondtun_set_rescue_uploads(0);
    CU_ASSERT_EQUAL(copies(XQC_CONN_TYPE_CLIENT, 5000, 200, XQC_FRAME_BIT_STREAM), 0);
    wlb_test_fixture_t f;
    phone(&f);
    line(&f, 0, 500, 0);
    line(&f, 1, 5000, 32000);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_teardown(&f);
    xqc_bondtun_set_rescue_uploads(1);
    CU_ASSERT_EQUAL(copies(XQC_CONN_TYPE_CLIENT, 5000, 200, XQC_FRAME_BIT_STREAM), 1);
}

/* A call has the quick line to itself. The other one is all the data has, so
 * data doesn't wait for the quick one, and goes there again after the call.
 * (The other could carry the data as the call began, or they'd share the quick
 * one: call_line_test.c.) */
static void
a_calls_line_is_not_the_better_one(void)
{
    wlb_test_fixture_t f;
    phone(&f);
    line(&f, 0, 100, 32000);
    xqc_path_ctx_t *weak = line(&f, 1, 100, 32000);
    f.cong_states[0].bandwidth_Bps = f.cong_states[1].bandwidth_Bps = 1250000;
    for (int i = 0; i < 50; i++) {
        wlb_test_clock_advance(20 * MS);
        CU_ASSERT_EQUAL(xqc_bondtun_call_path(&f.conn, 1, 0), 0);
    }
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    weak->path_send_ctl->ctl_srtt = weak->path_send_ctl->ctl_latest_rtt = 5000 * MS;
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);
    wlb_test_clock_advance(4000 * MS);
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    wlb_test_teardown(&f);
}

int
main(void)
{
    CU_initialize_registry();
    CU_pSuite s = CU_add_suite("a line that can barely send", NULL, NULL);
    CU_add_test(s, "new data waits for the good line", new_data_waits_for_the_good_line);
    CU_add_test(s, "busy lines share an upload", busy_lines_share);
    CU_add_test(s, "a queue that stops moving shows in a second", a_queue_that_stops_shows);
    CU_add_test(s, "a server is unchanged", a_server_is_unchanged);
    CU_add_test(s, "stuck data is sent again, once", stuck_data_is_sent_again_once);
    CU_add_test(s, "off leaves uploads alone", off_leaves_uploads_alone);
    CU_add_test(s, "a call's line is not the better one", a_calls_line_is_not_the_better_one);
    CU_basic_set_mode(CU_BRM_VERBOSE);
    CU_basic_run_tests();
    unsigned failed = CU_get_number_of_failures();
    CU_cleanup_registry();
    return failed ? 1 : 0;
}
