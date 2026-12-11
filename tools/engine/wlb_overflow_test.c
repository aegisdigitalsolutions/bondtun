
/* ───── Bondtun (tools/engine-patches.sh 12): borrowed lines only add ─────
 * A STANDBY line (one borrowed from another device: the phone adds it with
 * MQVPN_PATH_FLAG_BACKUP, and the other end learns it from PATH_STANDBY) is
 * the overflow tier under WLB. While this device's own lines are up it
 * carries only what they can't take right now; with them down it carries
 * everything; new flows pin to own lines, and flows that had to pin to a
 * borrowed line move back when an own line returns. */

static void
wlb_bt_borrowed(xqc_path_ctx_t *p)
{
    p->app_path_status = XQC_APP_PATH_STATUS_STANDBY;
}

/* Own line with room: the borrowed line gets nothing, even though it is
 * faster and wider, and nothing pins to it. */
void
xqc_test_wlb_bt_borrowed_waits_while_own_has_room(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);

    wlb_test_add_path(&f, 0, /* srtt */ 30000, /* cwnd */ 64 * 1024, 0);
    wlb_bt_borrowed(wlb_test_add_path(&f, 1, 10000, 256 * 1024, 0));

    CU_ASSERT_EQUAL(wlb_test_count_unpinned_path(&f, 1, 200), 0);
    for (int i = 0; i < 8; i++) {
        uint32_t flow = 0x20000000u + (uint32_t)i;
        CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);   /* pins */
        CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);   /* the pin */
    }
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_control(&f), 0);

    wlb_test_teardown(&f);
}

/* Own line full: what it can't take goes on the borrowed line, and a flow
 * that spilled there goes back to its own line as soon as there's room. */
void
xqc_test_wlb_bt_borrowed_takes_the_overflow(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);

    wlb_test_add_path(&f, 0, 30000, 16 * 1024, 0);
    wlb_bt_borrowed(wlb_test_add_path(&f, 1, 10000, 256 * 1024, 0));

    uint32_t flow = 0x21000000u;
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);

    f.send_ctls[0].ctl_bytes_in_flight = 16 * 1024;     /* own line full */
    CU_ASSERT_EQUAL(wlb_test_invoke_unpinned(&f), 1);
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 1);       /* spills */
    CU_ASSERT_EQUAL(wlb_test_invoke_stream(&f), 1);

    f.send_ctls[0].ctl_bytes_in_flight = 0;             /* room again */
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_unpinned(&f), 0);

    wlb_test_teardown(&f);
}

/* A second own line full too: the overflow goes to the other own line
 * first, the borrowed line only once both are full. */
void
xqc_test_wlb_bt_own_lines_fill_before_borrowed(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);

    wlb_test_add_path(&f, 0, 30000, 16 * 1024, 16 * 1024);  /* own, full */
    wlb_test_add_path(&f, 1, 40000, 16 * 1024, 0);          /* own, room */
    wlb_bt_borrowed(wlb_test_add_path(&f, 2, 10000, 256 * 1024, 0));

    CU_ASSERT_EQUAL(wlb_test_count_unpinned_path(&f, 2, 50), 0);
    f.send_ctls[1].ctl_bytes_in_flight = 16 * 1024;
    CU_ASSERT_EQUAL(wlb_test_invoke_unpinned(&f), 2);

    wlb_test_teardown(&f);
}

/* Own lines down: the borrowed lines carry everything, shared between them
 * as usual; when an own line comes back, flows pinned to borrowed lines
 * move back to it. */
void
xqc_test_wlb_bt_borrowed_carry_all_until_own_returns(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);

    xqc_path_ctx_t *own = wlb_test_add_path(&f, 0, 30000, 64 * 1024, 0);
    wlb_bt_borrowed(wlb_test_add_path(&f, 1, 10000, 64 * 1024, 0));
    wlb_bt_borrowed(wlb_test_add_path(&f, 2, 10000, 64 * 1024, 0));
    wlb_test_drain_initial_round(&f);

    wlb_test_detach_path(own);
    wlb_test_clock_advance(2000000);
    int on1 = 0, on2 = 0;
    for (int i = 0; i < 200; i++) {
        uint64_t got = wlb_test_invoke_unpinned(&f);
        on1 += got == 1;
        on2 += got == 2;
    }
    CU_ASSERT_EQUAL(on1 + on2, 200);
    CU_ASSERT_TRUE(on1 > 0 && on2 > 0);

    uint32_t flow = 0x22000000u;
    (void)wlb_test_invoke(&f, flow);
    uint64_t pinned = wlb_test_invoke(&f, flow);
    CU_ASSERT_TRUE(pinned == 1 || pinned == 2);

    wlb_test_reattach_path(&f, own);
    wlb_test_clock_advance(2000000);
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);
    wlb_test_clock_advance(2000000);
    CU_ASSERT_EQUAL(wlb_test_invoke(&f, flow), 0);
    CU_ASSERT_EQUAL(wlb_test_invoke_unpinned(&f), 0);

    wlb_test_teardown(&f);
}

/* Only borrowed lines from the start (this device's own aren't up): they
 * share the traffic like any lines. */
void
xqc_test_wlb_bt_only_borrowed_lines_share(void)
{
    wlb_test_fixture_t f;
    wlb_test_setup(&f);

    wlb_bt_borrowed(wlb_test_add_path(&f, 0, 10000, 64 * 1024, 0));
    wlb_bt_borrowed(wlb_test_add_path(&f, 1, 10000, 64 * 1024, 0));

    CU_ASSERT_TRUE(wlb_test_count_unpinned_path(&f, 0, 200) > 0);
    CU_ASSERT_TRUE(wlb_test_count_unpinned_path(&f, 1, 200) > 0);

    wlb_test_teardown(&f);
}
