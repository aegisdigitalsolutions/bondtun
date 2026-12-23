/* Bondtun (tools/engine-patches.sh section 15): a call's home line. A call
 * (its SIP signalling and its audio) runs on one line, the home line, and
 * stays there until that line dies; then it moves once, to the best line that
 * works, and stays on that one. A line that still answers but can't carry a
 * call any more (a cell that downloads fine and can barely send) counts as
 * dead too. While the audio runs, everything else uses the other lines, if
 * there are any. Between calls nothing is held back.
 *
 * The phone picks the home line ([Lines] call-line, its own cellular unless
 * set otherwise). The server follows the phone: its home line is the one the
 * phone's audio arrives on.
 * Pasted into the WLB scheduler (xqc_scheduler_wlb.c), whose lines it reads;
 * tools/engine/call_line_test.c. */

/* A packet or two that looks like audio is no call: it takes this many, none
 * this far apart (a silent talker still sends a few a second). */
#define BT_CALL_MIN_AUDIO 10
#define BT_CALL_QUIET_US (3ULL * 1000000)
/* The server changes lines only once the phone's audio has stopped coming in
 * on the old one, so a stray copy on another line doesn't move the call. */
#define BT_CALL_MOVED_US (300ULL * 1000)
/* The phone's line can't carry a call: 15% of what it sends lost, or 800 ms to
 * hear back, for 2 s without a break while another line does better. Far above
 * a busy moment (stock moved a call at 2%). New calls keep off it for a while. */
#define BT_CALL_BAD_LOSS 15.0
#define BT_CALL_BAD_US (800ULL * 1000)
#define BT_CALL_BAD_FOR_US (2ULL * 1000000)
#define BT_CALL_AVOID_US (300ULL * 1000000)

static xqc_bool_t
bt_call_running(const wlb_bt_call_t *c, uint64_t now_us)
{
    return c->audio_n >= BT_CALL_MIN_AUDIO && now_us < c->audio_us + BT_CALL_QUIET_US;
}

static void
bt_call_audio(wlb_bt_call_t *c, uint64_t now_us)
{
    if (now_us >= c->audio_us + BT_CALL_QUIET_US) {
        c->audio_n = 0;
    }
    if (c->audio_n < BT_CALL_MIN_AUDIO) {
        c->audio_n++;
    }
    c->audio_us = now_us;
}

/* Whether the call had to leave this line because it couldn't carry it. */
static xqc_bool_t
bt_call_left(const wlb_bt_call_t *c, uint64_t path_id, uint64_t now_us)
{
    return c->left_us != 0 && c->left == path_id && now_us < c->left_us + BT_CALL_AVOID_US;
}

/* The line other traffic keeps off right now, or WLB_NO_PATH_ID: no call, or
 * the call's line is the only good one left (then they share it). */
static uint64_t
bt_call_reserved(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t now_us)
{
    if (!s->bt_call.has_home || !bt_call_running(&s->bt_call, now_us)
        || wlb_find_path_ctx(conn, s->bt_call.home) == NULL)
    {
        return WLB_NO_PATH_ID;
    }
    xqc_list_head_t *pos, *next;
    xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
        xqc_path_ctx_t *p = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
        if (p->path_id != s->bt_call.home && wlb_path_schedulable(p)
            && !bt_call_left(&s->bt_call, p->path_id, now_us)
            && p->app_path_status != XQC_APP_PATH_STATUS_STANDBY)
        {
            return s->bt_call.home;
        }
    }
    return WLB_NO_PATH_ID;
}

/* The working line with the least delay, other than not; a backup line only if
 * no other works. */
static xqc_path_ctx_t *
bt_call_best_line(xqc_connection_t *conn, uint64_t not)
{
    xqc_path_ctx_t *best = NULL;
    xqc_list_head_t *pos, *next;
    xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
        xqc_path_ctx_t *p = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
        if (!wlb_path_schedulable(p) || p->path_id == not) {
            continue;
        }
        if (best != NULL) {
            xqc_bool_t p_bak = p->app_path_status == XQC_APP_PATH_STATUS_STANDBY;
            xqc_bool_t b_bak = best->app_path_status == XQC_APP_PATH_STATUS_STANDBY;
            if (p_bak != b_bak ? p_bak
                : xqc_send_ctl_get_srtt(p->path_send_ctl)
                  >= xqc_send_ctl_get_srtt(best->path_send_ctl))
            {
                continue;
            }
        }
        best = p;
    }
    return best;
}

/* The line to leave home for, when home has been too bad for a call for long
 * enough; else NULL. */
static xqc_path_ctx_t *
bt_call_better_line(wlb_bt_call_t *c, xqc_connection_t *conn, xqc_path_ctx_t *home,
                    uint64_t now_us)
{
    double loss = xqc_path_recent_loss_rate(home);
    xqc_usec_t srtt = xqc_send_ctl_get_srtt(home->path_send_ctl);
    if (loss < BT_CALL_BAD_LOSS && srtt < BT_CALL_BAD_US) {
        c->bad_us = 0;
        return NULL;
    }
    if (c->bad_us == 0) {
        c->bad_us = now_us;
    }
    if (now_us < c->bad_us + BT_CALL_BAD_FOR_US) {
        return NULL;
    }
    xqc_path_ctx_t *p = bt_call_best_line(conn, home->path_id);
    if (p == NULL || bt_call_left(c, p->path_id, now_us)) {
        return NULL;
    }
    /* Its delay may be the data it carries, which leaves it when the call
     * comes; its loss has to be well under home's. */
    if (loss >= BT_CALL_BAD_LOSS ? xqc_path_recent_loss_rate(p) >= loss / 2
        : xqc_send_ctl_get_srtt(p->path_send_ctl) >= srtt / 2)
    {
        return NULL;
    }
    return p;
}

static xqc_wlb_scheduler_t *
bt_call_sched(xqc_connection_t *conn)
{
    return conn && conn->scheduler && conn->scheduler_callback
           && conn->scheduler_callback->xqc_scheduler_get_path == xqc_wlb_scheduler_get_path
           ? conn->scheduler : NULL;
}

/* The line for a call's packet about to be sent (audio: 1, signalling: 0).
 * prefer is the line the phone's setting asks for, UINT64_MAX for none. Between
 * calls the home line goes back to it; during one it doesn't. UINT64_MAX: no
 * line to name, send it like any other packet. */
uint64_t
xqc_bondtun_call_path(xqc_connection_t *conn, int audio, uint64_t prefer)
{
    xqc_wlb_scheduler_t *s = bt_call_sched(conn);
    if (s == NULL) {
        return UINT64_MAX;
    }
    wlb_bt_call_t *c = &s->bt_call;
    uint64_t now_us = xqc_monotonic_timestamp();
    xqc_bool_t between = now_us >= c->audio_us + BT_CALL_QUIET_US;
    xqc_path_ctx_t *home = c->has_home ? wlb_find_path_ctx(conn, c->home) : NULL;
    if (prefer != UINT64_MAX && bt_call_left(c, prefer, now_us)) {
        prefer = UINT64_MAX;
    }
    if (between) {
        c->bad_us = 0;
    } else if (audio && home != NULL && conn->conn_type == XQC_CONN_TYPE_CLIENT) {
        xqc_path_ctx_t *better = bt_call_better_line(c, conn, home, now_us);
        if (better != NULL) {
            xqc_log(conn->log, XQC_LOG_INFO, "|bondtun|call line|path:%ui|left:%ui|too bad for a call|",
                    better->path_id, home->path_id);
            c->left = home->path_id;
            c->left_us = now_us;
            c->bad_us = 0;
            c->home = better->path_id;
            home = better;
        }
    }
    if (home == NULL || (between && home->path_id != prefer)) {
        xqc_path_ctx_t *want = prefer != UINT64_MAX ? wlb_find_path_ctx(conn, prefer) : NULL;
        if (want == NULL) {
            want = home != NULL ? home : bt_call_best_line(conn, UINT64_MAX);
        }
        if (want == NULL) {
            return UINT64_MAX;
        }
        if (!c->has_home || c->home != want->path_id) {
            xqc_log(conn->log, XQC_LOG_INFO, "|bondtun|call line|path:%ui|", want->path_id);
        }
        c->home = want->path_id;
        c->has_home = XQC_TRUE;
        home = want;
    }
    if (audio) {
        bt_call_audio(c, now_us);
    }
    return home->path_id;
}

/* The server got a call's packet from the phone: the call's line is the one it
 * came on. Signalling is also sent as copies on every line, so it only counts
 * until there is audio. */
void
xqc_bondtun_call_heard(xqc_connection_t *conn, int audio)
{
    xqc_wlb_scheduler_t *s = bt_call_sched(conn);
    if (s == NULL) {
        return;
    }
    wlb_bt_call_t *c = &s->bt_call;
    uint64_t now_us = xqc_monotonic_timestamp(), on = conn->bt_dgram_rx_path;
    if (!audio) {
        if (!c->has_home) {
            c->home = on;
            c->has_home = XQC_TRUE;
        }
        return;
    }
    if (!c->has_home || c->home != on) {
        if (!c->has_home || now_us >= c->heard_us + BT_CALL_MOVED_US
            || wlb_find_path_ctx(conn, c->home) == NULL)
        {
            c->home = on;
            c->has_home = XQC_TRUE;
            xqc_log(conn->log, XQC_LOG_INFO, "|bondtun|call line|path:%ui|", on);
        }
    }
    if (c->home == on) {
        c->heard_us = now_us;
    }
    bt_call_audio(c, now_us);
}
