/* Bondtun (tools/engine-patches.sh section 17): a call's home line. A call
 * (its SIP signalling and its audio) runs on one line, the home line, and
 * stays there until that line dies; then it moves once, to the best line that
 * works, and stays on that one. A line that still answers but can't carry a
 * call any more (a cell that downloads fine and can barely send) counts as
 * dead too. While the audio runs, everything else uses the other lines, if
 * they can carry it: with only a weak line beside the call's, data would go
 * from full speed to almost nothing for as long as the call lasts, so then it
 * shares the call's line, behind the audio. Between calls nothing is held back.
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
 * hear back, two looks in a row (one a second), while another line does
 * better. Far above a busy moment (stock moved a call at 2%). New calls keep
 * off it for a while. */
#define BT_CALL_BAD_PCT 15
#define BT_CALL_BAD_US (800ULL * 1000)
#define BT_CALL_LOOK_US (1ULL * 1000000)
#define BT_CALL_BAD_LOOKS 2
#define BT_CALL_AVOID_US (300ULL * 1000000)
/* The other lines can carry the data when, together, they are good for half of
 * what the call's line was good for as the call began. What a phone sends fills
 * the queue in front of the call's audio, so there this much is enough. */
#define BT_CALL_PHONE_Bps (2000ULL * 1000 / 8)
/* During the call, each second: the other lines have more than they can send and
 * passed on less than that half, or than this (the call may have begun with
 * nothing going on, which says little), twice in a row. */
#define BT_CALL_SERVER_Bps (10000ULL * 1000 / 8)
#define BT_CALL_WEAK_LOOKS 2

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

/* A line that data could use instead of the call's. */
static xqc_bool_t
bt_call_other(const wlb_bt_call_t *c, xqc_path_ctx_t *p, uint64_t now_us)
{
    return p->path_id != c->home && wlb_path_schedulable(p) && !bt_call_left(c, p->path_id, now_us)
           && p->app_path_status != XQC_APP_PATH_STATUS_STANDBY;
}

/* Whether a line has all it can take: its window is about full, or its answers
 * are missing or very late. */
static xqc_bool_t
bt_call_swamped(xqc_path_ctx_t *p)
{
    xqc_send_ctl_t *ctl = p->path_send_ctl;
    uint64_t cwnd = xqc_bt_cc(ctl)->xqc_cong_ctl_get_cwnd(ctl->ctl_cong);
    return (uint64_t)ctl->ctl_bytes_in_flight + p->path_schedule_bytes >= cwnd / 4 * 3
           || xqc_send_ctl_get_effective_pto_count(ctl) > 0
           || xqc_send_ctl_get_srtt(ctl) >= BT_CALL_BAD_US;
}

/* Decides, as a call begins on home and then once a second, whether the other
 * lines can carry the data. Once they couldn't, data shares the call's line
 * until the call ends or changes lines, rather than go back and forth. */
static void
bt_call_judge(wlb_bt_call_t *c, xqc_connection_t *conn, xqc_path_ctx_t *home, uint64_t now_us)
{
    xqc_bool_t first = !c->judged || c->judged_home != home->path_id;
    if (!first && (c->share || now_us < c->judged_us + BT_CALL_LOOK_US)) {
        return;
    }
    uint64_t good = 0, delivered = 0;
    xqc_bool_t swamped = XQC_TRUE;
    xqc_list_head_t *pos, *next;
    xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
        xqc_path_ctx_t *p = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
        if (!bt_call_other(c, p, now_us)) {
            continue;
        }
        delivered += p->path_send_ctl->ctl_delivered;
        if (xqc_send_ctl_get_srtt(p->path_send_ctl) < BT_CALL_BAD_US) {
            good += xqc_send_ctl_get_est_bw(p->path_send_ctl);
        }
        swamped = swamped && bt_call_swamped(p);
    }

    xqc_bool_t phone = conn->conn_type == XQC_CONN_TYPE_CLIENT;
    if (first) {
        c->judged = XQC_TRUE;
        c->judged_home = home->path_id;
        c->need_Bps = xqc_send_ctl_get_est_bw(home->path_send_ctl) / 2;
        if (phone) {
            c->need_Bps = xqc_min(c->need_Bps, BT_CALL_PHONE_Bps);
        }
        c->share = good < c->need_Bps;
        c->weak_n = 0;
    } else {
        uint64_t took = now_us - c->judged_us;
        uint64_t need = xqc_max(c->need_Bps, phone ? BT_CALL_PHONE_Bps : BT_CALL_SERVER_Bps);
        /* longer than two looks: nothing was sent meanwhile; less than last
         * time: a line went away. Neither says anything. */
        xqc_bool_t weak = swamped && took < 2 * BT_CALL_LOOK_US && delivered >= c->judged_delivered
                          && (delivered - c->judged_delivered) * 1000000 / took < need;
        c->weak_n = weak ? c->weak_n + 1 : 0;
        c->share = c->weak_n >= BT_CALL_WEAK_LOOKS;
    }
    c->judged_us = now_us;
    c->judged_delivered = delivered;
    if (c->share) {
        xqc_log(conn->log, XQC_LOG_INFO, "|bondtun|call line|path:%ui|shared: the other lines are too weak|",
                home->path_id);
    }
}

/* The line other traffic keeps off right now, or WLB_NO_PATH_ID: no call, or
 * no other line that can carry the data (then they share it). */
static uint64_t
bt_call_reserved(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t now_us)
{
    wlb_bt_call_t *c = &s->bt_call;
    xqc_path_ctx_t *home = c->has_home && bt_call_running(c, now_us) ? wlb_find_path_ctx(conn, c->home) : NULL;
    xqc_list_head_t *pos, *next;
    if (home != NULL) {
        xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
            if (bt_call_other(c, xqc_list_entry(pos, xqc_path_ctx_t, path_list), now_us)) {
                bt_call_judge(c, conn, home, now_us);
                return c->share ? WLB_NO_PATH_ID : c->home;
            }
        }
    }
    c->judged = XQC_FALSE;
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

/* Starts a look at how a line does: its counts now. The engine's recent-loss
 * rate leaves out datagrams it doesn't send again, which is all of a call. */
static void
bt_call_count(wlb_bt_count_t *n, xqc_path_ctx_t *p)
{
    n->path = p != NULL ? p->path_id : WLB_NO_PATH_ID;
    n->sent = p != NULL ? p->path_send_ctl->ctl_dgram_send_count : 0;
    n->lost = p != NULL ? p->path_send_ctl->ctl_lost_dgram_cnt : 0;
}

/* Percent of its datagrams lost since then. */
static uint32_t
bt_call_loss(const wlb_bt_count_t *n, xqc_path_ctx_t *p)
{
    uint32_t sent = p->path_send_ctl->ctl_dgram_send_count - n->sent;
    uint32_t lost = p->path_send_ctl->ctl_lost_dgram_cnt - n->lost;
    return n->path == p->path_id && sent >= 10 ? (uint32_t)(100ULL * lost / sent) : 0;
}

/* The line to leave home for, when home has been too bad for a call for long
 * enough; else NULL. */
static xqc_path_ctx_t *
bt_call_better_line(wlb_bt_call_t *c, xqc_connection_t *conn, xqc_path_ctx_t *home,
                    uint64_t now_us)
{
    if (c->home_n.path == home->path_id && now_us < c->look_us + BT_CALL_LOOK_US) {
        return NULL;
    }
    if (c->home_n.path != home->path_id || now_us >= c->look_us + 2 * BT_CALL_LOOK_US) {
        c->bad_n = 0; /* a new line, or a silent talker: not one look after another */
        c->look_us = now_us;
        bt_call_count(&c->home_n, home);
        bt_call_count(&c->other_n, bt_call_best_line(conn, home->path_id));
        return NULL;
    }
    xqc_path_ctx_t *p = bt_call_best_line(conn, home->path_id);
    uint32_t loss = bt_call_loss(&c->home_n, home);
    uint32_t p_loss = p != NULL ? bt_call_loss(&c->other_n, p) : 0;
    xqc_usec_t srtt = xqc_send_ctl_get_srtt(home->path_send_ctl);
    c->look_us = now_us;
    bt_call_count(&c->home_n, home);
    bt_call_count(&c->other_n, p);
    if (loss < BT_CALL_BAD_PCT && srtt < BT_CALL_BAD_US) {
        c->bad_n = 0;
        return NULL;
    }
    if (c->bad_n < BT_CALL_BAD_LOOKS) {
        c->bad_n++;
    }
    if (c->bad_n < BT_CALL_BAD_LOOKS || p == NULL || bt_call_left(c, p->path_id, now_us)) {
        return NULL;
    }
    /* The other line's delay may be the data it carries, which leaves it when
     * the call comes, so against loss only its loss counts. */
    if (loss >= BT_CALL_BAD_PCT ? p_loss >= loss / 2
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

/* The same for the other parts of the engine (section 16). */
uint64_t
xqc_bt_call_line_kept(xqc_connection_t *conn)
{
    xqc_wlb_scheduler_t *s = bt_call_sched(conn);
    return s != NULL ? bt_call_reserved(s, conn, xqc_monotonic_timestamp()) : WLB_NO_PATH_ID;
}

/* The phone's call-line is off: its calls go like any other packet. */
void
xqc_bondtun_call_off(xqc_connection_t *conn)
{
    conn->bt_call_off = XQC_TRUE;
}

/* The line for a call's packet about to be sent (audio: 1, signalling: 0).
 * prefer is the line the phone's setting asks for, UINT64_MAX for none. Between
 * calls the home line goes back to it; during one it doesn't. UINT64_MAX: no
 * line to name, send it like any other packet. */
uint64_t
xqc_bondtun_call_path(xqc_connection_t *conn, int audio, uint64_t prefer)
{
    xqc_wlb_scheduler_t *s = bt_call_sched(conn);
    if (s == NULL || conn->bt_call_off) {
        return UINT64_MAX;
    }
    wlb_bt_call_t *c = &s->bt_call;
    uint64_t now_us = xqc_monotonic_timestamp();
    xqc_bool_t between = now_us >= c->audio_us + BT_CALL_QUIET_US;
    xqc_path_ctx_t *home = c->has_home ? wlb_find_path_ctx(conn, c->home) : NULL;
    if (prefer != UINT64_MAX && bt_call_left(c, prefer, now_us)) {
        prefer = UINT64_MAX;
    }
    if (audio && home != NULL && conn->conn_type == XQC_CONN_TYPE_CLIENT) {
        xqc_path_ctx_t *better = bt_call_better_line(c, conn, home, now_us);
        if (better != NULL) {
            xqc_log(conn->log, XQC_LOG_INFO, "|bondtun|call line|path:%ui|left:%ui|too bad for a call|",
                    better->path_id, home->path_id);
            c->left = home->path_id;
            c->left_us = now_us;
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
    if (s == NULL || conn->bt_call_off) {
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
