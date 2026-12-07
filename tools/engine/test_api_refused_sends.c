
/* ── Bondtun (tools/engine-patches.sh 9): a line whose sends are refused ──
 * Not built on its own: engine-patches.sh puts it into the engine's
 * tests/test_api.c, which has the fixtures it uses (fake transport, mock
 * log, ASSERT_*), and runs it with the engine's other API tests. */

int mqvpn_bondtun_send_refused_ms(mqvpn_client_t *c, mqvpn_path_handle_t path);

static uint64_t g_bt_refused_now_us;

static uint64_t
bt_refused_clock(void *ctx)
{
    (void)ctx;
    return g_bt_refused_now_us;
}

/* How long every send on a line has been refused: the apps drop a line once
 * this passes a second, so whatever waits for it moves to the other lines. */
TEST(bondtun_send_refused_ms_follows_refused_sends)
{
    g_bt_refused_now_us = 5000000;
    mqvpn_config_t *cfg = mqvpn_config_new();
    mqvpn_config_set_server(cfg, "127.0.0.1", 1);
    mqvpn_config_set_clock(cfg, bt_refused_clock, NULL);
    mqvpn_client_callbacks_t cbs = MQVPN_CLIENT_CALLBACKS_INIT;
    cbs.tun_output = dummy_tun_output;
    cbs.tunnel_config_ready = dummy_config_ready;
    cbs.log = mock_log;
    mqvpn_client_t *c = mqvpn_client_new(cfg, &cbs, NULL);
    mqvpn_config_free(cfg);
    ASSERT_NE(c, NULL);
    struct sockaddr_in sa = {0};
    sa.sin_family = AF_INET;
    sa.sin_port = htons(1);
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    mqvpn_client_set_server_addr(c, (struct sockaddr *)&sa, sizeof(sa));
    fake_transport_t *t = next_fake();
    t->mode = FAKE_ACCEPT_ALL;
    mqvpn_path_handle_t h = mqvpn_client_add_path(c, NULL, fake_path_ops(), t, NULL);
    ASSERT_NE(h, (mqvpn_path_handle_t)-1);
    uint8_t a[10] = {0};
    mqvpn_datagram_t d = {a, sizeof(a)};

    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h), 0);     /* nothing sent yet */
    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h + 99), -1); /* no such line */

    /* refused: the streak runs from the first refusal */
    t->mode = FAKE_FAILED;
    ASSERT_EQ(mqvpn_client_test_transport_send(c, h, &d, 1), MQVPN_TX_FAILED);
    g_bt_refused_now_us += 400000;
    ASSERT_EQ(mqvpn_client_test_transport_send(c, h, &d, 1), MQVPN_TX_FAILED);
    g_bt_refused_now_us += 800000;
    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h), 1200);

    /* a full socket buffer is the line being busy, not refusing: no change */
    t->mode = FAKE_WOULD_BLOCK;
    ASSERT_EQ(mqvpn_client_test_transport_send(c, h, &d, 1), MQVPN_TX_WOULD_BLOCK);
    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h), 1200);

    /* one send that goes through ends it */
    t->mode = FAKE_ACCEPT_ALL;
    ASSERT_EQ(mqvpn_client_test_transport_send(c, h, &d, 1), 1);
    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h), 0);

    /* a transport that returns 0 (contract violation) refuses too */
    t->mode = FAKE_ZERO;
    ASSERT_EQ(mqvpn_client_test_transport_send(c, h, &d, 1), MQVPN_TX_FAILED);
    g_bt_refused_now_us += 5000;
    ASSERT_EQ(mqvpn_bondtun_send_refused_ms(c, h), 5);

    mqvpn_client_destroy(c);
}
