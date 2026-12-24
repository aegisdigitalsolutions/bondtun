/* Bondtun (tools/engine-patches.sh 18): keep quiet lines awake.
 *
 * A phone's modem naps when nothing has moved for a moment (reported for
 * iPhones: about 1.5 s), and the carrier parks a line's radio after about
 * 10 s. The next packet then waits for the line to wake: the ping of a phone
 * nobody is using jumps by hundreds of ms, and what was sent meanwhile piles
 * up and arrives at once. The stock keepalive, every 15 s, is far too slow to
 * prevent either.
 *
 * With keep-warm set, a line that has sent nothing for that long, and has
 * nothing unconfirmed, sends one PING. So:
 *   - a busy line sends none: its own traffic keeps it awake;
 *   - a line that stopped answering gets none: its PING stays unconfirmed.
 *     A PING every second there would keep restarting the timer that notices
 *     a dead line and moves its data to the others.
 * Included by xqc_timer.c. Set before connecting; 0: off, stock's 15 s only. */
uint32_t xqc_bt_keep_warm_ms = 0;
void xqc_bondtun_set_keep_warm(uint32_t ms);

void
xqc_bondtun_set_keep_warm(uint32_t ms)
{
    xqc_bt_keep_warm_ms = ms;
}

#define XQC_BT_WARM_LEAST_MS 20 /* never look more often than this */

/* Until the ping timer should look again, in ms; the 15 s keepalive keeps its
 * own time in conn->bt_ping_due. */
static xqc_usec_t
xqc_bt_keep_warm(xqc_connection_t *conn, xqc_usec_t now)
{
    xqc_usec_t every = (xqc_usec_t)xqc_bt_keep_warm_ms * 1000, next = every, quiet;
    xqc_list_head_t *pos, *n;

    xqc_list_for_each_safe(pos, n, &conn->conn_paths_list) {
        xqc_path_ctx_t *path = xqc_list_entry(pos, xqc_path_ctx_t, path_list);
        xqc_send_ctl_t *ctl = path->path_send_ctl;
        if (path->path_state != XQC_PATH_STATE_ACTIVE || xqc_path_is_quiet_standby(path)
            || ctl->ctl_bytes_in_flight > 0 || ctl->ctl_pto_count > 0)
        {
            continue;
        }
        quiet = now > ctl->ctl_last_inflight_pkt_sent_time
                    ? now - ctl->ctl_last_inflight_pkt_sent_time : 0;
        if (quiet >= every) {
            xqc_path_send_ping_to_probe(path, XQC_PNS_APP_DATA, XQC_PATH_SPECIFIED_BY_PQP);
        } else {
            next = xqc_min(next, every - quiet);
        }
    }
    return xqc_max(next / 1000, XQC_BT_WARM_LEAST_MS);
}

/* The ping timer's next delay, in ms; sets the 15 s keepalive when it is due. */
static xqc_usec_t
xqc_bt_ping_timer(xqc_connection_t *conn, xqc_usec_t now)
{
    if (xqc_bt_keep_warm_ms == 0 || xqc_bt_keep_warm_ms >= XQC_PING_TIMEOUT) {
        conn->conn_flag |= XQC_CONN_FLAG_PING;
        return XQC_PING_TIMEOUT;
    }
    if (conn->bt_ping_due == 0) {
        conn->bt_ping_due = now + XQC_PING_TIMEOUT * 1000;
    } else if (now >= conn->bt_ping_due) {
        conn->conn_flag |= XQC_CONN_FLAG_PING;
        conn->bt_ping_due = now + XQC_PING_TIMEOUT * 1000;
    }
    if (conn->conn_state != XQC_CONN_STATE_ESTABED || !conn->enable_multipath) {
        return xqc_bt_keep_warm_ms;
    }
    return xqc_bt_keep_warm(conn, now);
}
