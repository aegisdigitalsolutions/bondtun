
#include "src/transport/scheduler/xqc_scheduler_wlb.h"

/* Bondtun (tools/engine-patches.sh 16): upload data stuck on a line that can
 * barely send. Phones only: a server's sending stays as it was. */

/* New upload data keeps off a line that takes this many times as long as the
 * best one to hear back, and this much more. */
#define XQC_BT_SLOW_TIMES 2
#define XQC_BT_SLOW_US (200ULL * 1000)
/* What a line already has is sent again only when it is much slower than that,
 * or this late with its answer. Two busy lines often differ by a second, and
 * sending again too soon costs them speed (measured: 0.9 of 4.6 Mbps). */
#define XQC_BT_STUCK_TIMES 3
#define XQC_BT_STUCK_US (1000ULL * 1000)
#define XQC_BT_LATE_US (1500ULL * 1000)
/* How often to look at what a line passed on, and how much it must have had to
 * judge it by. */
#define XQC_BT_LOOK_US (1000ULL * 1000)
#define XQC_BT_LOOK_BYTES 16000
/* A cell often drops to a third of its speed for a second: that is no reason
 * to leave it, so the time is counted as this many times shorter. */
#define XQC_BT_DIP 4

/* [Engine] rescue-uploads in the profile; off: uploads go as in the stock engine. */
static int xqc_bt_rescue_on = 1;

void xqc_bondtun_set_rescue_uploads(int on);

void
xqc_bondtun_set_rescue_uploads(int on)
{
    xqc_bt_rescue_on = on != 0;
}

/* The line a running call has to itself (section 17), UINT64_MAX for none:
 * no data goes there, so other lines aren't measured against it. */
uint64_t xqc_bt_call_line_kept(xqc_connection_t *conn);

/* How long the line needs for what it has, from how much it passed on in the
 * last second: a line that stops passing data on shows here within a second or
 * two, and in its answers only once the queue in front of them has gone. */
static void
xqc_bt_watch_drain(xqc_send_ctl_t *ctl, xqc_usec_t now)
{
    xqc_usec_t took = now - ctl->ctl_bt_look_us;
    if (took < XQC_BT_LOOK_US) {
        return;
    }
    uint64_t had = ctl->ctl_bt_look_inflight;
    uint64_t passed = ctl->ctl_delivered - ctl->ctl_bt_look_delivered;
    if (had > 0 && passed >= had) {
        ctl->ctl_bt_drain_us = 0;
    } else if (had >= XQC_BT_LOOK_BYTES && took < 2 * XQC_BT_LOOK_US) {
        ctl->ctl_bt_drain_us = took * had / xqc_max(passed, 1) / XQC_BT_DIP;
    } /* else too little to tell: as it was */
    ctl->ctl_bt_look_us = now;
    ctl->ctl_bt_look_inflight = ctl->ctl_bytes_in_flight;
    ctl->ctl_bt_look_delivered = ctl->ctl_delivered;
}

/* What a line takes: by its answers, the lower of the average and the last one
 * (a line that recovers counts as good again from its first quick answer), or
 * by how fast it passes on what it has. */
static xqc_usec_t
xqc_bt_path_takes(xqc_path_ctx_t *path)
{
    xqc_send_ctl_t *ctl = path->path_send_ctl;
    return xqc_max(xqc_min(ctl->ctl_srtt, ctl->ctl_latest_rtt), ctl->ctl_bt_drain_us);
}

/* The better of two lines for upload data; best may be NULL, and so is the
 * answer while neither is known to work. */
xqc_path_ctx_t *
xqc_bt_better_path(xqc_path_ctx_t *best, xqc_path_ctx_t *path)
{
    xqc_send_ctl_t *ctl = path->path_send_ctl;
    if (path->path_state != XQC_PATH_STATE_ACTIVE
        || path->app_path_status == XQC_APP_PATH_STATUS_FROZEN
        || (path->path_flag & XQC_PATH_FLAG_SOCKET_ERROR)
        || ctl == NULL
        || ctl->ctl_first_rtt_sample_time == 0
        || xqc_send_ctl_get_effective_pto_count(ctl) != 0)
    {
        return best;
    }
    return best == NULL || xqc_bt_path_takes(path) < xqc_bt_path_takes(best) ? path : best;
}

static xqc_bool_t
xqc_bt_path_slow(xqc_path_ctx_t *path, xqc_path_ctx_t *best, uint64_t times,
    xqc_usec_t more)
{
    return path != best && path->path_send_ctl->ctl_first_rtt_sample_time != 0
           && xqc_bt_path_takes(path) > times * best->path_send_ctl->ctl_srtt + more;
}

/* Whether new upload data should wait for best, the best line it may use,
 * rather than go on this one. A slow line still gets one packet at a time,
 * which shows when it recovers; if that one gets stuck, it is rescued like any
 * other. */
xqc_bool_t
xqc_bt_keep_upload_off(xqc_connection_t *conn, xqc_path_ctx_t *path, xqc_path_ctx_t *best)
{
    return xqc_bt_rescue_on && conn->conn_type == XQC_CONN_TYPE_CLIENT && best != NULL
           && path->path_send_ctl->ctl_bytes_in_flight + path->path_schedule_bytes != 0
           && xqc_bt_path_slow(path, best, XQC_BT_SLOW_TIMES, XQC_BT_SLOW_US);
}

/* Sends upload data again, once, on a better line when the line it went out on
 * is slow or late with its answer. The first copy to arrive counts. */
void
xqc_bt_rescue_stuck_upload(xqc_connection_t *conn)
{
    if (!xqc_bt_rescue_on || conn->conn_type != XQC_CONN_TYPE_CLIENT
        /* a connection has its own copy of the scheduler's table */
        || conn->scheduler_callback->xqc_scheduler_get_path
           != xqc_wlb_scheduler_cb.xqc_scheduler_get_path
        || conn->conn_settings.mp_enable_reinjection != 0) /* the profile's own reinjection */
    {
        return;
    }
    xqc_usec_t now = xqc_monotonic_timestamp();
    xqc_list_head_t *pos, *next;
    xqc_path_ctx_t *path, *best = NULL;
    uint64_t call_line = xqc_bt_call_line_kept(conn);
    xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
        path = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
        if (path->path_send_ctl != NULL) {
            xqc_bt_watch_drain(path->path_send_ctl, now);
            if (path->path_id != call_line) {
                best = xqc_bt_better_path(best, path);
            }
        }
    }
    if (best == NULL) {
        return;
    }

    xqc_usec_t soonest = best->path_send_ctl->ctl_srtt; /* no gain before that */
    xqc_bool_t rescued = XQC_FALSE;

    xqc_list_for_each_safe(pos, next,
                           &conn->conn_send_queue->sndq_unacked_packets[XQC_PNS_APP_DATA])
    {
        xqc_packet_out_t *po = xqc_list_entry(pos, xqc_packet_out_t, po_list);
        if (now < po->po_sent_time + soonest) {
            break; /* oldest first: the rest went out later still */
        }
        if (!(po->po_frame_types & XQC_FRAME_BIT_STREAM)
            || !(po->po_flag & XQC_POF_IN_FLIGHT)
            || (po->po_flag & XQC_POF_NOT_REINJECT)
            || XQC_MP_PKT_REINJECTED(po)
            || po->po_path_id == best->path_id)
        {
            continue;
        }
        path = xqc_conn_find_path_by_path_id(conn, po->po_path_id);
        if (path == NULL || path->path_send_ctl == NULL) {
            continue;
        }
        xqc_send_ctl_t *ctl = path->path_send_ctl;
        if (!xqc_bt_path_slow(path, best, XQC_BT_STUCK_TIMES, XQC_BT_STUCK_US)
            && now < po->po_sent_time + ctl->ctl_srtt + 4 * ctl->ctl_rttvar + XQC_BT_LATE_US)
        {
            continue;
        }
        if (xqc_conn_try_reinject_packet(conn, po) != XQC_OK) {
            break; /* the better line is full: next time */
        }
        rescued = XQC_TRUE;
    }

    if (rescued) {
        xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {
            path = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
            xqc_list_splice_tail_init(&path->path_reinj_tmp_buf,
                                      &path->path_schedule_buf[XQC_SEND_TYPE_NORMAL]);
        }
    }
}
