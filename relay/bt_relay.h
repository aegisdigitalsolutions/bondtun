/* Bondtun line sharing ("lanes from other devices").
 *
 * A device that lends its lines (the S26, or an iPhone sharing its cellular)
 * runs a LENDER: a small UDP relay on its local network. A device that bonds
 * runs one RELAY PATH per borrowed line: an engine path whose datagrams go to
 * the lender, which forwards them to the exit server out of the chosen line
 * and sends the replies back. The engine's packets are already encrypted
 * end to end (QUIC); the lender never sees inside them.
 *
 * Wire format (all on one UDP port, default 4600):
 *
 *   bonding device -> lender
 *     data    : 0xB7 | engine datagram
 *     hello   : 0x00 'H' ver | token[8] | uplink | fam(4|6) | addr | port(BE16) | who
 *     probe   : 0x00 'P' ver | token[8] | who
 *   lender -> bonding device
 *     data    : engine datagram, unchanged (QUIC packets never start with 0x00)
 *     ack     : 0x00 'A' ver | uplink | status
 *     offer   : 0x00 'O' ver | uplink mask | name length | name
 *
 * who = name length | name: the bonding device's own name, so the lender can
 * leave one out by name and say who uses its lines. Optional: older versions
 * don't send it, and older lenders ignore it.
 *
 * token = first 8 bytes of SHA-256("bondtun-relay|" + team key), computed by
 * the caller (CryptoKit / Go crypto/sha256): only devices
 * that share the team key can use each other's lines. A hello binds the
 * sender's address to one uplink and one target (the exit server); data from
 * an address that has not said hello is dropped.
 */
#ifndef BT_RELAY_H
#define BT_RELAY_H

#include <stdint.h>
#include <sys/socket.h>
#include "libmqvpn.h"

#ifdef __cplusplus
extern "C" {
#endif

#define BT_RELAY_PORT 4600
#define BT_RELAY_VER 1
#define BT_DATA_MAGIC 0xB7
#define BT_UPLINK_CELL 0
#define BT_UPLINK_WIFI 1
#define BT_UPLINKS 2

/* ack status */
#define BT_ACK_UP 1        /* uplink connected, forwarding */
#define BT_ACK_DOWN 0      /* that uplink is not connected on the lender right now */
#define BT_ACK_BADTOKEN 2  /* team key mismatch */

/* Longest device name, in bytes; the app cuts at a character. */
#define BT_NAME_MAX 31
/* In an offer's uplink mask: this lender was told not to lend to you. */
#define BT_OFFER_NOT_YOU 0x80

/* ── bonding side: one relay path = one borrowed line ── */

typedef struct {
    uint64_t acked_ms;    /* monotonic ms of the last ack with status UP (0 = never) */
    uint64_t hello_ms;    /* monotonic ms of the last hello sent */
    int last_status;      /* last ack status, -1 = no ack yet */
    uint64_t tx_datagrams, rx_datagrams, tx_bytes, rx_bytes;
} bt_relay_status_t;

/* This device's name, sent with every probe and hello from now on. */
void bt_relay_set_name(const char *name);

/* fd: a UDP socket the caller created, made non-blocking and bound to the
 * local-network interface (the caller owns and closes it). relay = the
 * lender's address; target = the exit server; uplink = which of the lender's
 * lines (BT_UPLINK_*). */
int bt_relay_path_new(int fd, const struct sockaddr *relay, socklen_t relay_len,
                      const struct sockaddr *target, socklen_t target_len, uint8_t uplink,
                      const uint8_t token[8], void **out_ctx);
const mqvpn_path_ops_t *bt_relay_path_ops(void);
/* Another exit server for this line: the lender hears of it in a hello right
 * away. Engine thread. */
int bt_relay_path_set_target(void *ctx, const struct sockaddr *target, socklen_t target_len);
void bt_relay_path_free(void *ctx);  /* = ops.release; never closes the fd */

/* Sends a hello (call every couple of seconds from the engine thread). */
int bt_relay_path_hello(void *ctx);

/* Reads every pending datagram: lender control messages update the status,
 * engine datagrams go to mqvpn_client_on_socket_recv with `peer` (the server
 * address the engine was given) as the sender. Returns datagrams handed to
 * the engine, or -1. */
int bt_relay_path_drain(void *ctx, mqvpn_client_t *client, mqvpn_path_handle_t handle,
                        const struct sockaddr *peer, socklen_t peer_len, int budget);

void bt_relay_path_status(const void *ctx, bt_relay_status_t *out);

/* ── discovery: ask an address whether a lender is there ── */

/* Sends a probe from fd to addr. */
int bt_relay_probe_send(int fd, const struct sockaddr *addr, socklen_t addr_len,
                        const uint8_t token[8]);

/* Parses an offer: returns 1 and fills mask/name if buf is an offer. */
int bt_relay_parse_offer(const uint8_t *buf, size_t len, uint8_t *uplink_mask, char *name,
                         size_t name_cap);

/* ── lending side ── */

typedef struct {
    uint32_t struct_size;
    int listen_fd;                /* bound UDP socket on the local network (caller owns) */
    uint8_t token[8];
    char name[32];                /* shown to borrowers, e.g. "Jeff's iPhone" */
    /* Per uplink: the interface the upstream sockets are pinned to.
     * ifindex 0 + ifname "" = uplink not offered. On Darwin ifindex is used
     * (IP_BOUND_IF); on Linux ifname (SO_BINDTODEVICE, tests use ""=unbound
     * with ifindex -1 meaning "offered, no pinning"). */
    int uplink_ifindex[BT_UPLINKS];
    char uplink_ifname[BT_UPLINKS][16];
} bt_lender_opts_t;

typedef struct bt_lender_s bt_lender_t;

typedef struct {
    uint64_t clients;
    uint64_t up_bytes[BT_UPLINKS], down_bytes[BT_UPLINKS];
    uint64_t bad_token, unknown_client;
} bt_lender_stats_t;

/* Starts a lender on its own thread. Returns NULL on failure. */
bt_lender_t *bt_lender_start(const bt_lender_opts_t *opts);
/* Marks an uplink usable or not (e.g. cellular went away). */
void bt_lender_set_uplink(bt_lender_t *l, int uplink, int ifindex, const char *ifname);
void bt_lender_get_stats(bt_lender_t *l, bt_lender_stats_t *out);
/* The devices not to lend to, by name, one per line; the rest may borrow.
 * One that is borrowing is told its line is down with its next hello. */
void bt_lender_set_blocked(bt_lender_t *l, const char *names);

typedef struct {
    char name[BT_NAME_MAX + 1]; /* "": a version that doesn't say */
    uint64_t up_bytes, down_bytes; /* since the lender started */
} bt_borrower_t;

/* The devices using this lender's lines now. Returns how many were filled in. */
int bt_lender_borrowers(bt_lender_t *l, bt_borrower_t *out, int cap);
/* Stops the thread and closes the upstream sockets (not listen_fd). */
void bt_lender_stop(bt_lender_t *l);

#ifdef __cplusplus
}
#endif
#endif
