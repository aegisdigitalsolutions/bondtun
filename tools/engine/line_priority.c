
/* Bondtun (tools/engine-patches.sh section 21): line priority. The phone's
 * Links screen says which lines are used first and which last; the phone's
 * uploads and, told over the tunnel, the server's downloads both follow it.
 * What is sent goes on the first lines while they have room and the rest on
 * the next ones, so no line's room is left unused while something waits. Only
 * the lines listed here differ from normal; with none listed nothing changes.
 * (Weights alone don't do it: a line that is hardly used is taken for a slow
 * one, and stays hardly used.)
 * Pasted into the WLB scheduler (xqc_scheduler_wlb.c), whose lines it reads;
 * tools/engine/line_priority_test.c. */

/* 1 first, 0 normal, -1 last; a backup line after all of them. Every line is 0
 * while none is listed. */
static int
bt_prio_rank(xqc_connection_t *conn, xqc_path_ctx_t *path)
{
    if (conn->bt_prio_n == 0) {
        return 0;
    }
    if (path->app_path_status == XQC_APP_PATH_STATUS_STANDBY) {
        return -2;
    }
    for (uint32_t i = 0; i < conn->bt_prio_n; i++) {
        if (conn->bt_prio_path[i] == path->path_id) {
            return conn->bt_prio_level[i];
        }
    }
    return 0;
}

/* Whether a line is about as busy as it gets: near its estimated rate, or, as
 * that is often too high (it remembers bursts), at a good part of it with a
 * queue building up. */
static xqc_bool_t
bt_prio_full(const wlb_path_weight_t *w, xqc_path_ctx_t *path)
{
    xqc_send_ctl_t *ctl = path->path_send_ctl;
    uint64_t est_Bps = xqc_send_ctl_get_est_bw(ctl), Bps = w->goodput_ewma_Bps;
    return est_Bps > 0
           && (Bps >= est_Bps / 4 * 3
               || (Bps >= est_Bps / 3
                   && xqc_send_ctl_get_srtt(ctl) >= ctl->ctl_minrtt / 2 * 3 + 10000));
}

/* Whether a packet of its own (inner UDP, not placed by flow) has to wait there
 * for longer than about 20 ms: the line is sending as fast as it can. */
static xqc_bool_t
bt_prio_waits(xqc_packet_out_t *packet_out, xqc_path_ctx_t *path)
{
    return packet_out->po_flow_hash == WLB_FLOW_HASH_UNPINNED
           && path->path_schedule_bytes > xqc_send_ctl_get_est_bw(path->path_send_ctl) / 50 + 3000;
}

/* The rank to pick from now: the best one that has a line with room, for this
 * packet or (packet_out NULL) for a new flow. BT_PRIO_ANY: any line, by weight. */
static int
bt_prio_top(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t bt_free,
            xqc_packet_out_t *packet_out, int check_cwnd)
{
    int top = BT_PRIO_ANY;
    for (int i = 0; conn->bt_prio_n > 0 && i < s->n_paths; i++) {
        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);
        if (path == NULL || path->path_id == bt_free || bt_prio_rank(conn, path) <= top
            || (packet_out == NULL ? bt_prio_full(&s->paths[i], path)
                : (check_cwnd && !xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd))
                  || bt_prio_waits(packet_out, path)))
        {
            continue;
        }
        top = bt_prio_rank(conn, path);
    }
    return top;
}

/* Once a second: flows that share a full line give way one at a time to a line
 * further down with room, and come back when they fit again. */
#define BT_PRIO_STAY_US (10ULL * 1000000)

static void
bt_prio_balance(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t now_us)
{
    if (conn->bt_prio_n == 0) {
        return;
    }
    uint64_t bt_free = bt_call_reserved(s, conn, now_us);
    /* the best line with room, and the best full one with flows to spare */
    wlb_flow_entry_t *biggest[WLB_MAX_PATHS] = {0};
    int busy[WLB_MAX_PATHS] = {0};
    for (int k = 0; k < WLB_FLOW_TABLE_SIZE; k++) {
        wlb_flow_entry_t *e = &s->flows[k];
        if (e->hash == 0 || e->hash == WLB_FLOW_TOMBSTONE || e->bytes < WLB_BT_HEAVY_BYTES) {
            continue;
        }
        for (int i = 0; i < s->n_paths; i++) {
            if (s->paths[i].path_id == e->path_id) {
                busy[i]++;
                if (biggest[i] == NULL || e->bytes > biggest[i]->bytes) {
                    biggest[i] = e;
                }
                break;
            }
        }
    }
    int from = -1, to = -1, from_rank = 0, to_rank = 0;
    for (int i = 0; i < s->n_paths; i++) { /* down */
        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);
        if (path != NULL && busy[i] >= 2 && bt_prio_full(&s->paths[i], path)
            && (from < 0 || bt_prio_rank(conn, path) > from_rank))
        {
            from = i;
            from_rank = bt_prio_rank(conn, path);
        }
    }
    for (int i = 0; from >= 0 && i < s->n_paths; i++) {
        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);
        if (path != NULL && path->path_id != bt_free && bt_prio_rank(conn, path) < from_rank
            && !bt_prio_full(&s->paths[i], path) && (to < 0 || bt_prio_rank(conn, path) > to_rank))
        {
            to = i;
            to_rank = bt_prio_rank(conn, path);
        }
    }
    if (to >= 0) {
        s->bt_prio_moved_us = now_us;
        biggest[from]->path_id = s->paths[to].path_id;
        return;
    }
    if (now_us < s->bt_prio_moved_us + BT_PRIO_STAY_US) {
        return;
    }
    for (int i = 0; i < s->n_paths; i++) { /* back up, if all of it fits */
        xqc_path_ctx_t *low = wlb_find_path_ctx(conn, s->paths[i].path_id);
        for (int k = 0; low != NULL && busy[i] > 0 && k < s->n_paths; k++) {
            xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[k].path_id);
            if (path != NULL && path->path_id != bt_free
                && bt_prio_rank(conn, path) > bt_prio_rank(conn, low)
                && !bt_prio_full(&s->paths[k], path)
                && s->paths[k].goodput_ewma_Bps + biggest[i]->bytes
                   <= xqc_send_ctl_get_est_bw(path->path_send_ctl) / 10 * 9)
            {
                biggest[i]->path_id = path->path_id;
                return;
            }
        }
    }
}

/* The lines that aren't normal, all of them at once (n = 0: every line is
 * normal). Running flows are placed again, so a change shows at once; a call
 * keeps its own line (section 17). */
void
xqc_bondtun_set_priorities(xqc_connection_t *conn, const uint64_t *paths, const int8_t *levels, size_t n)
{
    if (conn == NULL) {
        return;
    }
    n = xqc_min(n, XQC_BT_PRIO_MAX);
    if (n == conn->bt_prio_n
        && (n == 0 || (memcmp(paths, conn->bt_prio_path, n * sizeof(*paths)) == 0
                       && memcmp(levels, conn->bt_prio_level, n) == 0)))
    {
        return;
    }
    for (size_t i = 0; i < n; i++) {
        conn->bt_prio_path[i] = paths[i];
        conn->bt_prio_level[i] = levels[i];
    }
    conn->bt_prio_n = (uint32_t)n;
    xqc_wlb_scheduler_t *s = bt_call_sched(conn);
    if (s != NULL) {
        memset(s->flows, 0, sizeof(s->flows));
        s->force_refresh_paths = 1;
    }
}
