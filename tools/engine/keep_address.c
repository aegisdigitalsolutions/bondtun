/* Bondtun (tools/engine-patches.sh 24): a phone keeps its tunnel address when
 * it reconnects. Pasted into mqvpn_server.c. The phone's request carries
 *   bondtun-keep: <32 hex digits>[;<the address it had>]
 * The digits are random, made anew each time its tunnel starts, so nobody
 * else can name them. The phone's earlier session, which the server may still
 * hold (30 minutes, section 11), ends, and the phone gets that address back;
 * after a server restart, the one it names if nobody has it. */
#define BT_KEEP_ID_LEN 32

/* 1 and the id (and address, or 0.0.0.0) if the header is well formed. */
static int
bt_keep_parse(const char *v, size_t len, char id[BT_KEEP_ID_LEN + 1], struct in_addr *had)
{
    char ip[INET_ADDRSTRLEN];
    had->s_addr = 0;
    if (!v || len < BT_KEEP_ID_LEN) return 0;
    for (int i = 0; i < BT_KEEP_ID_LEN; i++) {
        if (!((v[i] >= '0' && v[i] <= '9') || (v[i] >= 'a' && v[i] <= 'f'))) return 0;
    }
    memcpy(id, v, BT_KEEP_ID_LEN);
    id[BT_KEEP_ID_LEN] = '\0';
    if (len == BT_KEEP_ID_LEN) return 1;
    size_t n = len - BT_KEEP_ID_LEN - 1;
    if (v[BT_KEEP_ID_LEN] != ';' || n >= sizeof(ip)) return 0;
    memcpy(ip, v + BT_KEEP_ID_LEN + 1, n);
    ip[n] = '\0';
    return inet_pton(AF_INET, ip, had) == 1;
}

/* After the login, before the session limit is checked. */
static void
bt_keep_take_over(mqvpn_server_t *s, svr_conn_t *conn, const char *v, size_t len)
{
    char id[BT_KEEP_ID_LEN + 1];
    struct in_addr had;
    conn->bt_keep_id[0] = '\0';
    conn->bt_keep_want.s_addr = 0;
    if (!bt_keep_parse(v, len, id, &had)) return;
    memcpy(conn->bt_keep_id, id, sizeof(id));
    conn->bt_keep_want = had;
    for (int i = 0; i <= MQVPN_ADDR_POOL_MAX; i++) {
        svr_conn_t *old = s->sessions[i];
        if (!old || old == conn || strcmp(old->bt_keep_id, id) != 0 ||
            strcmp(old->username, conn->username) != 0)
            continue;
        conn->bt_keep_want = old->assigned_ip;
        LOG_I(s, "a phone reconnected: its earlier session ends, its address stays");
        svr_evict_session(s, old);
        break;
    }
}
