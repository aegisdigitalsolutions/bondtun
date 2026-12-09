/* Bondtun: the tunnel's first packets, as the phone sends them.
 *
 * Makes a client with the phones' engine (libmqvpn with Bondtun's changes),
 * points it at a server address on UDP 443 with a pinned link and a website
 * name (sni), and writes every datagram it would send, one per line:
 *   <destination port> <hex bytes>
 * Nothing goes on the network: the line's transport only records. Read the
 * output with tools/engine/carrier_view.py, which opens those packets the way
 * a carrier's inspection box can and checks what it would see.
 *
 *   carrier_view [sni [port]]      (default www.google.com 443)
 */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "libmqvpn.h"

static int g_port;
static int g_sent;

static int
record_send(void *ctx, const mqvpn_datagram_t *bufs, unsigned n, const struct sockaddr *peer,
            socklen_t peer_len)
{
    (void)ctx;
    int port = 0;
    if (peer && peer_len >= (socklen_t)sizeof(struct sockaddr_in) && peer->sa_family == AF_INET)
        port = ntohs(((const struct sockaddr_in *)peer)->sin_port);
    for (unsigned i = 0; i < n; i++) {
        printf("%d ", port);
        for (size_t j = 0; j < bufs[i].len; j++) printf("%02x", bufs[i].data[j]);
        printf("\n");
        g_sent++;
    }
    return (int)n;
}

static void
no_tun_output(const uint8_t *pkt, size_t len, void *ctx)
{
    (void)pkt;
    (void)len;
    (void)ctx;
}

static void
no_config(const mqvpn_tunnel_info_t *info, void *ctx)
{
    (void)info;
    (void)ctx;
}

int
main(int argc, char **argv)
{
    const char *sni = argc > 1 ? argv[1] : "www.google.com";
    g_port = argc > 2 ? atoi(argv[2]) : 443;

    mqvpn_config_t *cfg = mqvpn_config_new();
    /* 203.0.113.0/24 is for documentation: nothing real is ever reached. */
    if (mqvpn_config_set_server(cfg, "203.0.113.7", g_port) != MQVPN_OK ||
        mqvpn_config_set_tls_server_name(cfg, sni) != MQVPN_OK ||
        mqvpn_config_set_server_pin(cfg, "I7FvtHlDziB1xdZGyn_LS3mEDKTQoCGvgGp4_4HRzvM") != MQVPN_OK ||
        mqvpn_config_set_auth_key(cfg, "carrier-view") != MQVPN_OK) {
        fprintf(stderr, "carrier_view: config refused\n");
        return 2;
    }
    mqvpn_config_set_log_level(cfg, MQVPN_LOG_ERROR);

    mqvpn_client_callbacks_t cbs = MQVPN_CLIENT_CALLBACKS_INIT;
    cbs.tun_output = no_tun_output;
    cbs.tunnel_config_ready = no_config;
    mqvpn_client_t *c = mqvpn_client_new(cfg, &cbs, NULL);
    mqvpn_config_free(cfg);
    if (!c) {
        fprintf(stderr, "carrier_view: no client\n");
        return 2;
    }

    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)g_port);
    inet_pton(AF_INET, "203.0.113.7", &sa.sin_addr);
    mqvpn_client_set_server_addr(c, (struct sockaddr *)&sa, sizeof(sa));

    mqvpn_path_ops_t ops;
    memset(&ops, 0, sizeof(ops));
    ops.struct_size = sizeof(ops);
    ops.send = record_send;
    if (mqvpn_client_add_path(c, NULL, &ops, NULL, NULL) < 0) {
        fprintf(stderr, "carrier_view: no line\n");
        return 2;
    }
    if (mqvpn_client_connect(c) != MQVPN_OK) {
        fprintf(stderr, "carrier_view: connect refused\n");
        return 2;
    }
    /* The first flight goes out within a few ticks. */
    for (int i = 0; i < 20 && g_sent == 0; i++) {
        mqvpn_client_tick(c);
        struct timespec ts = {0, 5 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
    mqvpn_client_destroy(c);
    if (g_sent == 0) {
        fprintf(stderr, "carrier_view: the client sent nothing\n");
        return 1;
    }
    return 0;
}
