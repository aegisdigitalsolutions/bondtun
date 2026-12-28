
/* Bondtun (tools/android-patches.sh 9): a line borrowed from another device.
 * Pasted into src/platform/android/reactor.c. Same table and life cycle as the
 * phone's own lines (add, remove, close, released), but the datagrams go
 * through the lender (bt_relay.c) instead of the posix bind. Checked by
 * relay/test/reactor_test.c. */
mqvpn_path_handle_t
mqvpn_android_reactor_add_relay(mqvpn_android_reactor_t *r, mqvpn_client_t *client, int fd,
                                const char *name, const struct sockaddr *lender,
                                socklen_t lender_len, const struct sockaddr *server,
                                socklen_t server_len, uint8_t uplink, const uint8_t token[8],
                                uint32_t path_flags)
{
    entry_t *e = NULL;
    for (int i = 0; i < MQVPN_MAX_PATHS && !e; i++)
        if (r->e[i].state == MQVPN_REACTOR_ENTRY_FREE) e = &r->e[i];
    if (!e || !client || !name || !server || server_len > sizeof(e->peer)) {
        LOG_ERR("android-reactor: add_relay(%s): %s", name ? name : "",
                e ? "bad argument" : "table full");
        return -1;
    }

    mqvpn_path_desc_t desc;
    memset(&desc, 0, sizeof(desc));
    desc.struct_size = sizeof(desc);
    snprintf(desc.iface, sizeof(desc.iface), "%s", name);
    desc.flags = path_flags;
    struct sockaddr_storage ss;
    socklen_t ss_len = sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &ss_len) == 0 &&
        ss_len <= sizeof(desc.local_addr)) {
        memcpy(desc.local_addr, &ss, ss_len);
        desc.local_addr_len = ss_len;
    }

    void *ctx = NULL;
    if (bt_relay_path_new(fd, lender, lender_len, server, server_len, uplink, token, &ctx) !=
        MQVPN_OK) {
        LOG_ERR("android-reactor: add_relay(%s): bad lender or server address", name);
        return -1;
    }
    /* the lender drops data from an address that hasn't said hello */
    (void)bt_relay_path_hello(ctx);
    mqvpn_add_path_outcome_t outcome = MQVPN_ADD_PATH_OK;
    mqvpn_path_handle_t h =
        mqvpn_client_add_path(client, &desc, bt_relay_path_ops(), ctx, &outcome);
    if (h < 0) {
        LOG_ERR("android-reactor: add_relay(%s): library refused the path", name);
        bt_relay_path_free(ctx); /* add failed: still ours */
        return -1;
    }
    memset(e, 0, sizeof(*e));
    snprintf(e->tag, sizeof(e->tag), "%s", name);
    e->state = MQVPN_REACTOR_ENTRY_ATTACHED;
    e->fd = fd;
    e->handle = h;
    e->ctx = ctx;
    e->relay = 1;
    memcpy(&e->peer, server, server_len);
    e->peer_len = server_len;
    if (outcome != MQVPN_ADD_PATH_OK)
        LOG_WRN("android-reactor: path[%" PRId64 "] (%s) activation outcome=%d, kept", h,
                e->tag, (int)outcome);
    return h;
}

/* The borrowed line's entry while its transport is alive, or NULL. */
static entry_t *
find_relay(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle)
{
    entry_t *e = find_entry(r, handle);
    return e && e->relay && e->state == MQVPN_REACTOR_ENTRY_ATTACHED ? e : NULL;
}

int
mqvpn_android_reactor_relay_hello(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle)
{
    entry_t *e = find_relay(r, handle);
    if (!e) return -1;
    (void)bt_relay_path_hello(e->ctx); /* a refused send shows as a missing ack */
    return 0;
}

int
mqvpn_android_reactor_relay_status(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle,
                                   bt_relay_status_t *out)
{
    entry_t *e = find_relay(r, handle);
    if (!e) return -1;
    bt_relay_path_status(e->ctx, out);
    return 0;
}

/* The client moved to another server (engine-patches.sh 20): every borrowed
 * line's lender forwards there from now on. */
void
mqvpn_android_reactor_relay_set_server(mqvpn_android_reactor_t *r, const struct sockaddr *server,
                                       socklen_t server_len)
{
    for (int i = 0; i < MQVPN_MAX_PATHS; i++) {
        entry_t *e = &r->e[i];
        if (!e->relay || e->state != MQVPN_REACTOR_ENTRY_ATTACHED || server_len > sizeof(e->peer))
            continue;
        memset(&e->peer, 0, sizeof(e->peer));
        memcpy(&e->peer, server, server_len);
        e->peer_len = server_len;
        (void)bt_relay_path_set_target(e->ctx, server, server_len);
    }
}
