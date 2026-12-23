/* When a line comes back (tools/engine-patches.sh section 14): running flows
 * stay on the line they are on; new flows, and heavy ones that had lost their
 * line, take the returned one. A flow whose own line died still moves. Runs the engine's scheduler in
 * the engine's own test fixture (xquic tests/unittest/xqc_wlb_test.c: a fake
 * clock, made-up lines), against the library the server is built from. */
#include "tests/unittest/xqc_wlb_test.c"

#include <CUnit/Basic.h>

#define CALL 0x5A5A0001u /* a SIP call's audio */
#define BULK 0x00012345u /* a big download */

/* per_tick 100-byte packets of the flow every 20 ms, for ms: how many left on
 * path want. */
static int
send_on(wlb_test_fixture_t *f, uint32_t flow, int per_tick, int ms, uint64_t want)
{
    int n = 0;
    for (int t = 0; t < ms; t += 20) {
        wlb_test_clock_advance(20000);
        for (int i = 0; i < per_tick; i++) {
            n += wlb_test_invoke(f, flow) == want;
        }
    }
    return n;
}

/* One packet every 20 ms, like a call. */
static int
on_path(wlb_test_fixture_t *f, uint32_t flow, int ms, uint64_t want)
{
    return send_on(f, flow, 1, ms, want);
}

static uint64_t
pin_of(wlb_test_fixture_t *f, uint32_t flow)
{
    (void)wlb_test_invoke(f, flow);
    return wlb_test_invoke(f, flow);
}

/* A flow living on path want. */
static uint32_t
flow_on(wlb_test_fixture_t *f, uint32_t from, uint64_t want)
{
    for (uint32_t h = from; h < from + 64; h++) {
        if (pin_of(f, h) == want) {
            return h;
        }
    }
    CU_FAIL("no flow landed on the line");
    return from;
}

/* Two equal lines, both used. The other line drops for 5 s and returns: a call
 * and a download on the line that stayed never leave it. */
static void
running_flows_stay(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    xqc_path_ctx_t *p1 = wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    uint32_t call = flow_on(&f, CALL, 0), bulk = flow_on(&f, BULK, 0);

    wlb_test_detach_path(p1);
    CU_ASSERT_EQUAL(on_path(&f, call, 2500, 0), 125);
    CU_ASSERT_EQUAL(on_path(&f, bulk, 2500, 0), 125);
    wlb_test_reattach_path(&f, p1);
    int stayed = 0;
    for (int i = 0; i < 250; i++) { /* the two side by side, 5 s */
        wlb_test_clock_advance(20000);
        stayed += wlb_test_invoke(&f, call) == 0;
        stayed += wlb_test_invoke(&f, bulk) == 0;
    }
    CU_ASSERT_EQUAL(stayed, 500);
    wlb_test_teardown(&f);
}

/* A call on the line that dies moves at once, and does not jump back when that
 * line returns. */
static void
dead_line_moves_once(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    xqc_path_ctx_t *p1 = wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    uint32_t call = flow_on(&f, CALL, 1);

    wlb_test_detach_path(p1);
    CU_ASSERT_EQUAL(on_path(&f, call, 5000, 0), 250);
    wlb_test_reattach_path(&f, p1);
    CU_ASSERT_EQUAL(on_path(&f, call, 5000, 0), 250);
    wlb_test_teardown(&f);
}

/* A download (here 50 KB/s) knocked off its line goes back to it, within a
 * second; the one that was on the other line all along doesn't move. */
static void
download_goes_back(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    xqc_path_ctx_t *p1 = wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    uint32_t moved = flow_on(&f, BULK, 1), other = flow_on(&f, BULK + 100, 0);

    wlb_test_detach_path(p1);
    CU_ASSERT_EQUAL(send_on(&f, moved, 10, 5000, 0), 2500);
    CU_ASSERT_EQUAL(send_on(&f, other, 10, 3000, 0), 1500);
    /* both at once from here: 2 s to notice, then each on its own line */
    wlb_test_reattach_path(&f, p1);
    int stayed = 0, back = 0;
    for (int i = 0; i < 250; i++) {
        wlb_test_clock_advance(20000);
        for (int k = 0; k < 10; k++) {
            stayed += wlb_test_invoke(&f, other) == 0;
            back += i >= 100 && wlb_test_invoke(&f, moved) == 1;
            if (i < 100) {
                (void)wlb_test_invoke(&f, moved);
            }
        }
    }
    CU_ASSERT_EQUAL(stayed, 2500);
    CU_ASSERT_EQUAL(back, 1500);
    wlb_test_teardown(&f);
}

/* A call again, when its line goes silent instead of away (three timeouts in a row,
 * the socket still fine), with a third line to spare. */
static void
silent_line_moves_once(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    wlb_test_add_path(&f, 2, 20000, 64 * 1024, 0);
    uint32_t call = flow_on(&f, CALL, 1);

    f.send_ctls[1].ctl_pto_count = 3;
    uint64_t now = pin_of(&f, call);
    CU_ASSERT_NOT_EQUAL(now, 1);
    CU_ASSERT_EQUAL(on_path(&f, call, 5000, now), 250);
    f.send_ctls[1].ctl_pto_count = 0;
    CU_ASSERT_EQUAL(on_path(&f, call, 5000, now), 250);
    wlb_test_teardown(&f);
}

/* The line a flow stays on can still die after the other one came back. */
static void
survivor_can_die_later(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    xqc_path_ctx_t *p0 = wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    xqc_path_ctx_t *p1 = wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    uint32_t call = flow_on(&f, CALL, 0);

    wlb_test_detach_path(p1);
    (void)on_path(&f, call, 3000, 0);
    wlb_test_reattach_path(&f, p1);
    (void)on_path(&f, call, 3000, 0);
    wlb_test_detach_path(p0);
    CU_ASSERT_EQUAL(on_path(&f, call, 3000, 1), 150);
    wlb_test_teardown(&f);
}

/* New flows take the returned line, and a running flow whose own line is full
 * still spills onto it, so its speed is used. */
static void
returned_line_is_used(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);
    wlb_test_add_path(&f, 0, 20000, 64 * 1024, 0);
    xqc_path_ctx_t *p1 = wlb_test_add_path(&f, 1, 20000, 64 * 1024, 0);
    uint32_t bulk = flow_on(&f, BULK, 0);

    wlb_test_detach_path(p1);
    (void)on_path(&f, bulk, 3000, 0);
    wlb_test_reattach_path(&f, p1);
    (void)on_path(&f, bulk, 1100, 0);
    CU_ASSERT_EQUAL(pin_of(&f, 0x55556666), 1);
    f.send_ctls[0].ctl_bytes_in_flight = 64 * 1024;
    CU_ASSERT_EQUAL(on_path(&f, bulk, 1000, 1), 50);
    f.send_ctls[0].ctl_bytes_in_flight = 0;
    CU_ASSERT_EQUAL(on_path(&f, bulk, 1000, 0), 50);
    wlb_test_teardown(&f);
}

int
main(void)
{
    CU_initialize_registry();
    CU_pSuite s = CU_add_suite("a line comes back", NULL, NULL);
    CU_add_test(s, "running flows stay", running_flows_stay);
    CU_add_test(s, "a dead line's call moves once", dead_line_moves_once);
    CU_add_test(s, "a download goes back to its line", download_goes_back);
    CU_add_test(s, "a silent line's call moves once", silent_line_moves_once);
    CU_add_test(s, "the line it stays on can die later", survivor_can_die_later);
    CU_add_test(s, "the returned line is used", returned_line_is_used);
    CU_basic_set_mode(CU_BRM_VERBOSE);
    CU_basic_run_tests();
    unsigned failed = CU_get_number_of_failures();
    CU_cleanup_registry();
    return failed ? 1 : 0;
}
