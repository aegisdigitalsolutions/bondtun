// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 mp0rta and mqvpn contributors
// Modified for Bondtun: also exposes the line-sharing relay (relay/bt_relay.h).

#ifndef MQVPN_BRIDGING_H
#define MQVPN_BRIDGING_H
#include <libmqvpn.h>
#include <mqvpn_bind_posix.h>
#include "mqvpn_clock_shim.h"
#include "bt_relay.h"

// Global library log sink (src/log.h, an internal symbol of the static
// archive — like mqvpn_client_get_reorder_stats below): routes every global
// libmqvpn line to os_log. mqvpn_log_fn comes from libmqvpn.h. Set it once
// per process, before any client exists; the sink must be thread-safe (it
// runs on whichever thread logged) and must not log through mqvpn_log
// itself. It gets the message without the timestamp/level prefix or a
// trailing newline.
void mqvpn_log_set_sink(mqvpn_log_fn fn, void *user_ctx);

// Internal reorder stats API. reorder.h supplies mqvpn_reorder_stats_t + the
// percentile helpers; mqvpn_client_get_reorder_stats is internal but linkable
// from the static archive. Declared here (rather than pulling the full
// internal headers) to keep the bridged surface minimal. mqvpn_client_t stays
// opaque via libmqvpn.h.
#include "reorder.h"
int mqvpn_client_get_reorder_stats(const mqvpn_client_t *c, mqvpn_reorder_stats_t *out);

// Extension-side layout fingerprint (reorder_layout_shim.c).
uint64_t mqvpn_ext_reorder_layout_id(void);
// Residence-histogram bucket i (0 when out of range); reorder_layout_shim.c.
uint64_t mqvpn_shim_reorder_bucket(const mqvpn_reorder_stats_t *s, int i);

// Bondtun engine patch (tools/engine-patches.sh): the shared and per-connection
// upload queue sizes for the next connection; 0 keeps the built-in values.
void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);
// Faxe Tun (tools/engine-patches.sh): the tunnel's size while the TCP lane is
// on, for the next connection; 0 is Bond Tun.
void mqvpn_bondtun_set_faxe_mtu(int mtu);
// Hold limit (tools/engine-patches.sh): the most upload packets the next
// connection holds, waiting or sent and not yet confirmed; 0 keeps stock.
void mqvpn_bondtun_set_hold_limit(uint32_t packets);
/* engine-patches.sh 11: seconds of silence before the connection counts as dead; 0 keeps stock (120 s). */
void mqvpn_bondtun_set_dead_after(uint32_t ms);
/* engine-patches.sh 17: the line calls run on; 0 the least delay, 1 own cellular, 2 own Wi-Fi, 3 borrowed, 4 off. */
void mqvpn_bondtun_set_call_line(int line);
/* engine-patches.sh 16 and 19: rescue-uploads and thin-confirmations; 0 off. */
void xqc_bondtun_set_rescue_uploads(int on);
void xqc_bondtun_set_thin_acks(int on);
// BBR2 / BBR numbers (tools/engine-patches.sh, tools/engine/cc_knobs.tsv):
// algo "bbr2" or "bbr", the profile key, its value. 0 set, -1 unknown, -2 physically
// impossible (below the lowest, too big for the engine, not a number).
int mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value);
// engine-patches.sh 13: xqc_bondtun_cc_describe and mqvpn_client_bondtun_cc_echo
// come from libmqvpn.h (what this phone asks the server to match, and its answer).
// Every BBR2 / BBR number back to the protocol's own.
void mqvpn_bondtun_reset_cc_values(void);
// Upload limit and follow-% (tools/engine-patches.sh section 6): one budget for every
// line, from the next packet on. 0 turns each off; window, start and burst 0 keep
// 1000 ms, 10 Mbit/s and 64 KB.
void mqvpn_bondtun_set_upload_limits(uint64_t limit_bps, uint32_t follow_percent,
                                     uint32_t follow_window_ms, uint64_t follow_start_bps,
                                     uint32_t burst_bytes);
// The upload budget now and what the server confirmed lately, bits a second (0, 0: off).
void mqvpn_bondtun_upload_stats(uint64_t *rate_bps, uint64_t *delivered_bps);
// A line whose sends are refused (tools/engine-patches.sh section 9): how long the
// phone has refused every send on it, ms; 0 if its last send went through; -1 if
// there is no such line. Tick thread.
int mqvpn_bondtun_send_refused_ms(mqvpn_client_t *c, mqvpn_path_handle_t path);
// Another server for a client that isn't connected (tools/engine-patches.sh section 20).
// 0: switched, trying it now; -1: not now, nothing changed. Tick thread, never from a callback.
int mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni,
                                const char *key, int insecure, const char *pin,
                                const struct sockaddr *addr, socklen_t addrlen);

#endif
