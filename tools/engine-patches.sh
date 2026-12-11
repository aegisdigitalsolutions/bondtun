#!/usr/bin/env bash
# Bondtun's changes to the pinned engine source (engine.lock). CI runs this
# right after checking the engine out, before building it for the phones, and
# tools/server-engine.sh before building the server. Nothing here changes how
# a server sends until /etc/mqvpn/bondtun.conf says so (section 7). Each change
# stops the build if the source no longer looks as expected, so a new engine
# pin can't drop one silently.
#   tools/engine-patches.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=${1:-engine/mqvpn}

python3 - "$E" "$(cd "$(dirname "$0")" && pwd)" <<'PY'
import sys

E = sys.argv[1]
TOOLS = sys.argv[2]

def patch(rel, old, new, what):
    path = f"{E}/{rel}"
    s = open(path).read()
    if s.count(old) != 1:
        print(f"::error::engine-patches: {what}: expected text not found once in {rel}")
        sys.exit(1)
    open(path, "w").write(s.replace(old, new))
    print(f"engine-patches: {what}")

# 1. Upload delay under load ("Gaming Optimization" in Surge terms).
# Packets wait in one shared first-in-first-out queue of up to N packets;
# past it the engine's fair queue serves every connection in turn. Stock N
# is 256, tuned for 50+20 Mbit/s links. On a 2-4 Mbit/s phone uplink that is
# over a second of shared queue, so call audio waited behind uploads (robot
# voice) and upload ping reached 3.6 s. At 32 the shared part drains in about
# 150 ms at 2.3 Mbit/s and 10 ms at 30 Mbit/s. That is the phones' own: a
# server's sending (downloads, many lines' worth) keeps the engine's 256 unless
# bondtun.conf [Send] queue says otherwise (section 7).
patch("src/mqvpn_conn_settings.h",
      "#  define MQVPN_DGRAM_UNSENT_PACKETS 256\n#endif\n",
      "#  define MQVPN_DGRAM_UNSENT_PACKETS 256\n#endif\n"
      "/* Bondtun (tools/engine-patches.sh 1): a phone's own, for its uplink; a\n"
      " * server keeps the engine's above. */\n"
      "#define MQVPN_BONDTUN_CLIENT_DGRAM_UNSENT_PACKETS 32\n",
      "shared datagram queue: 32 packets on a phone")

# 2. Both queue sizes as settings (profile keys upload-queue and
# upload-fair-queue-kb; a server's bondtun.conf [Send] queue and
# fair-queue-kb): set before connecting, or before the server starts; 0 keeps
# the built-in value (section 1 for the shared queue).
patch("src/mqvpn_conn_settings.c",
      "#define XQC_SNDQ_MAX_PKTS 16384\n",
      "#define XQC_SNDQ_MAX_PKTS 16384\n"
      "\n"
      "/* Bondtun (tools/engine-patches.sh): queue sizes the app sets before a\n"
      " * connection is made; 0 keeps the built-in value. */\n"
      "uint32_t mqvpn_bondtun_dgram_unsent = 0;\n"
      "size_t mqvpn_bondtun_dgram_fq_bytes = 0;\n"
      "void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes)\n"
      "{\n"
      "    mqvpn_bondtun_dgram_unsent = packets;\n"
      "    mqvpn_bondtun_dgram_fq_bytes = fair_queue_bytes;\n"
      "}\n",
      "upload queue sizes settable at runtime")
patch("src/mqvpn_conn_settings.c",
      "    out->max_dgram_unsent_packets = MQVPN_DGRAM_UNSENT_PACKETS;\n",
      "    out->max_dgram_unsent_packets =\n"
      "        mqvpn_bondtun_dgram_unsent ? mqvpn_bondtun_dgram_unsent\n"
      "        : in->is_server            ? MQVPN_DGRAM_UNSENT_PACKETS\n"
      "                                   : MQVPN_BONDTUN_CLIENT_DGRAM_UNSENT_PACKETS;\n",
      "shared queue reads the runtime size")
patch("src/mqvpn_client.c",
      '#include "dgram_fq.h"\n',
      '#include "dgram_fq.h"\n'
      "extern size_t mqvpn_bondtun_dgram_fq_bytes; /* Bondtun: mqvpn_conn_settings.c */\n",
      "fair queue sees the runtime size")
patch("src/mqvpn_client.c",
      "    conn->dgram_fq = mqvpn_dgram_fq_new(MQVPN_DGRAM_FQ_MAX_BYTES, MQVPN_DGRAM_FQ_QUANTUM);\n",
      "    conn->dgram_fq = mqvpn_dgram_fq_new(\n"
      "        mqvpn_bondtun_dgram_fq_bytes ? mqvpn_bondtun_dgram_fq_bytes : MQVPN_DGRAM_FQ_MAX_BYTES,\n"
      "        MQVPN_DGRAM_FQ_QUANTUM);\n",
      "fair queue reads the runtime size")
patch("src/mqvpn_server.c",
      '#include "dgram_fq.h"\n',
      '#include "dgram_fq.h"\n'
      "extern size_t mqvpn_bondtun_dgram_fq_bytes; /* Bondtun: mqvpn_conn_settings.c */\n",
      "server fair queue sees the runtime size")
patch("src/mqvpn_server.c",
      "            mqvpn_dgram_fq_new(MQVPN_DGRAM_FQ_MAX_BYTES, MQVPN_DGRAM_FQ_QUANTUM);\n",
      "            mqvpn_dgram_fq_new(mqvpn_bondtun_dgram_fq_bytes ? mqvpn_bondtun_dgram_fq_bytes\n"
      "                                                            : MQVPN_DGRAM_FQ_MAX_BYTES,\n"
      "                               MQVPN_DGRAM_FQ_QUANTUM);\n",
      "server fair queue reads the runtime size")

# 3. Faxe Tun (profile: mode = faxe-tun, faxe-mtu). Stock, the phone's tunnel
# is as small as one QUIC DATAGRAM (about 1174 bytes at path-mtu 1280), so
# the phone handles every packet at that size. TCP on the TCP lane never
# needs that: lwIP ends it on the phone and its bytes ride QUIC streams, cut
# to the wire size by QUIC, and the lane is built for a 9000-byte tunnel
# (lwipopts.h TCP_MSS 8960). In Faxe Tun the tunnel is that big while the
# lane is on, so lane TCP moves in packets up to 9000 bytes; the wire packets
# stay at path-mtu. Everything else still has to fit one DATAGRAM:
#   - UDP and the rest: the engine already answers an oversized packet with
#     "too big" (ICMP), as stock; an IPv4 packet with DF clear is split
#     instead, as a router would (tools/engine/faxe_packets.c);
#   - TCP that skips the lane (over tcp-lane-max-flows, IPv6, a lane-less
#     flow): its SYN and SYN-ACK get an MSS that fits one DATAGRAM.
# The app sets the size before connecting; 0 (the default) is Bond Tun, and
# then none of this runs.
patch("src/mqvpn_client.c",
      "extern size_t mqvpn_bondtun_dgram_fq_bytes; /* Bondtun: mqvpn_conn_settings.c */\n",
      "extern size_t mqvpn_bondtun_dgram_fq_bytes; /* Bondtun: mqvpn_conn_settings.c */\n"
      "\n"
      "/* Bondtun Faxe Tun (tools/engine-patches.sh): the tunnel size the app asks\n"
      " * for while the TCP lane is on; 0 is Bond Tun. Set before connecting. */\n"
      "static int mqvpn_bondtun_faxe_mtu = 0;\n"
      "void mqvpn_bondtun_set_faxe_mtu(int mtu);\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_set_faxe_mtu(int mtu)\n"
      "{\n"
      "    mqvpn_bondtun_faxe_mtu = mtu > 0 ? mtu : 0;\n"
      "}\n"
      "\n"
      + open(f"{TOOLS}/engine/faxe_packets.c").read(),
      "Faxe Tun: size setting and packet helpers")
patch("src/mqvpn_client.c",
      "static int\n"
      "cli_tun_mtu(cli_conn_t *conn, int mtu)\n"
      "{\n"
      "    mqvpn_client_t *c = conn->client;\n"
      "    mtu = apply_mtu_cap(c->config.tun_mtu, mtu, c);\n"
      "    if (c->config.reorder.mode != MQVPN_REORDER_OFF && conn->peer_reorder_supported) {\n"
      "        mtu -= MQVPN_REORDER_HDR_LEN;\n"
      "        if (conn->addr6_assigned && mtu < IPV6_MIN_MTU) mtu = IPV6_MIN_MTU;\n"
      "    }\n"
      "    return mtu;\n"
      "}\n",
      "static int\n"
      "cli_dgram_tun_mtu(cli_conn_t *conn, int mtu)\n"
      "{\n"
      "    mqvpn_client_t *c = conn->client;\n"
      "    mtu = apply_mtu_cap(c->config.tun_mtu, mtu, c);\n"
      "    if (c->config.reorder.mode != MQVPN_REORDER_OFF && conn->peer_reorder_supported) {\n"
      "        mtu -= MQVPN_REORDER_HDR_LEN;\n"
      "        if (conn->addr6_assigned && mtu < IPV6_MIN_MTU) mtu = IPV6_MIN_MTU;\n"
      "    }\n"
      "    return mtu;\n"
      "}\n"
      "\n"
      "/* Bondtun Faxe Tun: the tunnel size while the TCP lane is on (hybrid, tcp\n"
      " * mode not raw), at most the lane's 9000 (lwipopts.h TCP_MSS 8960 + 40);\n"
      " * 0 for Bond Tun. */\n"
      "#define BONDTUN_FAXE_MAX_MTU 9000\n"
      "static int\n"
      "bondtun_faxe_mtu_for(const mqvpn_client_t *c)\n"
      "{\n"
      "#ifdef MQVPN_HYBRID_TCP_LANE_ENABLED\n"
      "    if (mqvpn_bondtun_faxe_mtu > 0 && c->config.hybrid.enabled &&\n"
      "        c->config.hybrid.tcp_mode != MQVPN_HYBRID_TCP_RAW)\n"
      "        return mqvpn_bondtun_faxe_mtu < BONDTUN_FAXE_MAX_MTU ? mqvpn_bondtun_faxe_mtu\n"
      "                                                             : BONDTUN_FAXE_MAX_MTU;\n"
      "#else\n"
      "    (void)c;\n"
      "#endif\n"
      "    return 0;\n"
      "}\n"
      "\n"
      "/* The Bond Tun size right now: the largest inner packet one DATAGRAM\n"
      " * carries, worked out as cli_dgram_tun_mtu does but without its log line;\n"
      " * 0 while unknown. */\n"
      "static int\n"
      "bondtun_dgram_budget(cli_conn_t *conn)\n"
      "{\n"
      "    mqvpn_client_t *c = conn->client;\n"
      "    if (conn->dgram_mss == 0) return 0;\n"
      "    size_t udp_mss = xqc_h3_ext_masque_udp_mss(conn->dgram_mss, conn->masque_stream_id);\n"
      "    if (udp_mss < 68) return 0;\n"
      "    int mtu = (int)udp_mss;\n"
      "    if (c->config.tun_mtu > 0 && c->config.tun_mtu < mtu) mtu = c->config.tun_mtu;\n"
      "    if (c->config.reorder.mode != MQVPN_REORDER_OFF && conn->peer_reorder_supported) {\n"
      "        mtu -= MQVPN_REORDER_HDR_LEN;\n"
      "        if (conn->addr6_assigned && mtu < IPV6_MIN_MTU) mtu = IPV6_MIN_MTU;\n"
      "    }\n"
      "    return mtu;\n"
      "}\n"
      "\n"
      "/* Bondtun Faxe Tun: a SYN or SYN-ACK of TCP outside the lane gets an MSS\n"
      " * that fits one DATAGRAM. */\n"
      "static void\n"
      "bondtun_clamp_for(cli_conn_t *conn, uint8_t *pkt, size_t len)\n"
      "{\n"
      "    int budget = bondtun_dgram_budget(conn);\n"
      "    if (budget > 0) bondtun_clamp_syn_mss(pkt, len, budget - 40, budget - 60);\n"
      "}\n"
      "\n"
      "static int\n"
      "cli_tun_mtu(cli_conn_t *conn, int mtu)\n"
      "{\n"
      "    mtu = cli_dgram_tun_mtu(conn, mtu);\n"
      "    int faxe = bondtun_faxe_mtu_for(conn->client);\n"
      "    if (faxe > mtu) {\n"
      "        LOG_I(conn->client, \"Faxe Tun: tunnel MTU %d (one DATAGRAM carries %d)\", faxe, mtu);\n"
      "        return faxe;\n"
      "    }\n"
      "    return mtu;\n"
      "}\n",
      "Faxe Tun: tunnel size while the TCP lane is on")
patch("src/mqvpn_client.c",
      "    c->dgram_recv++;\n"
      "    c->bytes_rx += len;\n"
      "    c->cbs.tun_output(fwd_pkt, len, c->user_ctx);\n",
      "    /* Bondtun Faxe Tun: SYN-ACKs of TCP outside the lane fit one DATAGRAM. */\n"
      "    if (bondtun_faxe_mtu_for(c) > 0) bondtun_clamp_for(conn, fwd_pkt, len);\n"
      "    c->dgram_recv++;\n"
      "    c->bytes_rx += len;\n"
      "    c->cbs.tun_output(fwd_pkt, len, c->user_ctx);\n",
      "Faxe Tun: MSS clamp on the way in")
patch("src/mqvpn_client.c",
      "int\n"
      "mqvpn_client_on_tun_packet(mqvpn_client_t *c, const uint8_t *pkt, size_t len)\n"
      "{\n",
      "static int\n"
      "cli_on_tun_packet_one(mqvpn_client_t *c, const uint8_t *pkt, size_t len)\n"
      "{\n",
      "Faxe Tun: one-packet send path")
patch("src/mqvpn_client.c",
      "    return tun_send_datagram(c, conn, pkt, len, do_stamp, &peek, redundant);\n"
      "}\n",
      "    /* Bondtun Faxe Tun: SYNs of TCP outside the lane fit one DATAGRAM\n"
      "     * (lane TCP never gets here). */\n"
      "    if (bondtun_faxe_mtu_for(c) > 0 && bondtun_is_tcp_syn(pkt, len)) {\n"
      "        uint8_t syn[MQVPN_DGRAM_STACK_BUF];\n"
      "        if (len <= sizeof(syn)) {\n"
      "            memcpy(syn, pkt, len);\n"
      "            bondtun_clamp_for(conn, syn, len);\n"
      "            return tun_send_datagram(c, conn, syn, len, do_stamp, &peek, redundant);\n"
      "        }\n"
      "    }\n"
      "    return tun_send_datagram(c, conn, pkt, len, do_stamp, &peek, redundant);\n"
      "}\n"
      "\n"
      "typedef struct {\n"
      "    mqvpn_client_t *c;\n"
      "    int rc, n;\n"
      "} bondtun_frag_ctx_t;\n"
      "\n"
      "static void\n"
      "bondtun_frag_emit(const uint8_t *frag, size_t len, void *ctx)\n"
      "{\n"
      "    bondtun_frag_ctx_t *fc = (bondtun_frag_ctx_t *)ctx;\n"
      "    int rc = cli_on_tun_packet_one(fc->c, frag, len);\n"
      "    if (fc->n++ == 0) fc->rc = rc;\n"
      "}\n"
      "\n"
      "int\n"
      "mqvpn_client_on_tun_packet(mqvpn_client_t *c, const uint8_t *pkt, size_t len)\n"
      "{\n"
      "    /* Bondtun Faxe Tun: an IPv4 packet with DF clear that is bigger than one\n"
      "     * DATAGRAM is split here, as a router would. TCP is left to the lane\n"
      "     * and the SYN clamp. If the first piece meets backpressure none went\n"
      "     * out, so the caller resends the whole packet. */\n"
      "    if (c && pkt && len > IPV4_MIN_HDR && (pkt[0] >> 4) == 4 && pkt[9] != 6 &&\n"
      "        !(pkt[6] & 0x40) && c->conn && c->conn->tunnel_ok && bondtun_faxe_mtu_for(c) > 0) {\n"
      "        int budget = bondtun_dgram_budget(c->conn);\n"
      "        if (budget >= 68 && len > (size_t)budget) {\n"
      "            if (c->conn->backpressure) return MQVPN_ERR_AGAIN;\n"
      "            bondtun_frag_ctx_t fc = {c, MQVPN_OK, 0};\n"
      "            if (bondtun_ipv4_fragment(pkt, len, budget, bondtun_frag_emit, &fc) > 0)\n"
      "                return fc.rc == MQVPN_ERR_AGAIN ? MQVPN_ERR_AGAIN : MQVPN_OK;\n"
      "        }\n"
      "    }\n"
      "    return cli_on_tun_packet_one(c, pkt, len);\n"
      "}\n",
      "Faxe Tun: MSS clamp on the way out, IPv4 splitting")

# 4. Hold limit (profile: hold-limit). Every packet the tunnel holds (written
# and waiting, or sent and not yet confirmed) is a ~608-byte record plus a
# ~1.5 KB buffer, and stock lets a connection hold 16384 of them: ~35 MB,
# sized for servers. An iPhone packet tunnel gets 50 MB in all, so a sender
# with nothing slowing it ("none") fills that and iOS ends the tunnel. The
# app sets the cap before connecting; at the cap, writes wait (the TCP lane
# stops taking data, so apps slow down) until confirmations free room.
# 0 keeps stock.
patch("src/mqvpn_conn_settings.c",
      "void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);\n",
      "void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);\n"
      "uint32_t mqvpn_bondtun_hold_packets = 0;\n"
      "void mqvpn_bondtun_set_hold_limit(uint32_t packets);\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_set_hold_limit(uint32_t packets)\n"
      "{\n"
      "    mqvpn_bondtun_hold_packets = packets;\n"
      "}\n",
      "hold limit: setting")
patch("src/mqvpn_conn_settings.c",
      "    out->sndq_packets_used_max = XQC_SNDQ_MAX_PKTS;\n",
      "    out->sndq_packets_used_max =\n"
      "        mqvpn_bondtun_hold_packets ? mqvpn_bondtun_hold_packets : XQC_SNDQ_MAX_PKTS;\n",
      "hold limit: the connection's send queue")

# 5. BBR2 and BBR numbers as settings (profile sections [BBR2] and [BBR]).
# xquic keeps each algorithm's numbers as file constants. They become plain
# variables, starting at the same values, plus a setter by name; the list is
# tools/engine/cc_knobs.tsv and the setter tools/engine/cc_knobs.c. The phone
# resets them and sets the profile's before each connection. These are the
# phone's own: they shape what the phone sends (uploads).
import re

def knob_rows(algo):
    rows = []
    for line in open(f"{TOOLS}/engine/cc_knobs.tsv"):
        if not line.strip() or line.startswith("#"):
            continue
        a, key, var, typ, scale, lo, hi = line.rstrip("\n").split("\t")
        if a == algo:
            rows.append(f'    {{"{key}", &{var}, \'{typ}\', {scale}, {lo}, {hi}, 0}}, \\\n')
    return "".join(rows)

def unconst(rel, pattern, repl, expected, what):
    path = f"{E}/{rel}"
    s = open(path).read()
    s2, n = re.subn(pattern, repl, s, flags=re.M)
    if n != expected:
        print(f"::error::engine-patches: {what}: {n} constants found in {rel}, expected {expected}")
        sys.exit(1)
    open(path, "w").write(s2)
    print(f"engine-patches: {what} ({n})")

def append(rel, text, what):
    path = f"{E}/{rel}"
    with open(path, "a") as f:
        f.write(text)
    print(f"engine-patches: {what}")

KNOBS_C = open(f"{TOOLS}/engine/cc_knobs.c").read()
BBR2 = "third_party/xquic/src/congestion_control/xqc_bbr2.c"
BBR = "third_party/xquic/src/congestion_control/xqc_bbr.c"

unconst(BBR2, r"^static const (float|bool|uint8_t|uint32_t|uint64_t|int) (xqc_bbr2_\w+)",
        r"static \1 \2", 42, "BBR2's numbers become variables")
patch(BBR2,
      "static float xqc_bbr2_pacing_rate_margin_percent = 0.01;\n",
      "static float xqc_bbr2_pacing_rate_margin_percent = 0.01;\n"
      "/* Bondtun: packets sent before the first answer (was a literal 32). */\n"
      "static uint32_t xqc_bbr2_initial_window_pkts = 32;\n",
      "BBR2's first window as a number")
patch(BBR2,
      "    bbr2->initial_congestion_window = 32 * XQC_BBR2_MAX_DATAGRAM_SIZE; \n",
      "    bbr2->initial_congestion_window =\n"
      "        xqc_bbr2_initial_window_pkts * XQC_BBR2_MAX_DATAGRAM_SIZE;\n",
      "BBR2's first window from that number")
append(BBR2, "\n#define BT_FN(n) xqc_bondtun_bbr2_##n\n#define BT_KNOB_LIST \\\n" + knob_rows("bbr2")
       + "\n" + KNOBS_C + "\n#undef BT_FN\n#undef BT_KNOB_LIST\n", "BBR2's numbers as settings")

unconst(BBR, r"^(?:static )?const (float|bool|uint32_t|uint64_t) (xqc_bbr2?_\w+)",
        r"\1 \2", 36, "BBR's numbers become variables")
patch(BBR,
      "#define XQC_BBR_INITIAL_WINDOW                                           \\\n"
      "    xqc_min(10 * XQC_BBR_MAX_DATAGRAMSIZE,                               \\\n"
      "            xqc_max(2 * XQC_BBR_MAX_DATAGRAMSIZE,                        \\\n"
      "                    XQC_BBR_INITIAL_WINDOW_MIN_BYTES))\n",
      "/* Bondtun: as a number of packets, 10 (the same at xquic's packet size). */\n"
      "uint32_t xqc_bbr_initial_window_pkts = 10;\n"
      "#define XQC_BBR_INITIAL_WINDOW (xqc_bbr_initial_window_pkts * XQC_BBR_MAX_DATAGRAMSIZE)\n",
      "BBR's first window as a number")
append(BBR, "\n#define BT_FN(n) xqc_bondtun_bbr_##n\n#define BT_KNOB_LIST \\\n" + knob_rows("bbr")
       + "\n" + KNOBS_C + "\n#undef BT_FN\n#undef BT_KNOB_LIST\n", "BBR's numbers as settings")

patch("src/mqvpn_conn_settings.c",
      "void mqvpn_bondtun_set_hold_limit(uint32_t packets);\n",
      "void mqvpn_bondtun_set_hold_limit(uint32_t packets);\n"
      "/* BBR2 and BBR numbers (tools/engine/cc_knobs.tsv), kept in xquic. */\n"
      "int xqc_bondtun_bbr2_set(const char *name, double value);\n"
      "void xqc_bondtun_bbr2_reset(void);\n"
      "int xqc_bondtun_bbr_set(const char *name, double value);\n"
      "void xqc_bondtun_bbr_reset(void);\n"
      "int mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value);\n"
      "void mqvpn_bondtun_reset_cc_values(void);\n"
      "\n"
      "/* 0: set. -1: no such number. -2: outside its range. */\n"
      "int\n"
      "mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value)\n"
      "{\n"
      "    if (algo && strcmp(algo, \"bbr2\") == 0) return xqc_bondtun_bbr2_set(name, value);\n"
      "    if (algo && strcmp(algo, \"bbr\") == 0) return xqc_bondtun_bbr_set(name, value);\n"
      "    return -1;\n"
      "}\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_reset_cc_values(void)\n"
      "{\n"
      "    xqc_bondtun_bbr2_reset();\n"
      "    xqc_bondtun_bbr_reset();\n"
      "}\n",
      "BBR2 and BBR numbers: the engine's setter")

# 6. The upload limit and follow-% (profile: upload-limit-mbps, follow-percent,
# follow-window-ms, follow-start-mbps, upload-burst-kb): one budget for every
# packet the phone sends that counts in flight, on any line, whatever the
# congestion control (tools/engine/send_governor.c, pasted into xqc_pacing.c).
# A short budget arms that line's pacing timer, so the packet waits in xquic's
# queue (bounded by the hold limit) and apps wait for room. What the server
# confirms for the first time feeds follow-%. Off until the phone sets it; the
# settings take effect on the next packet, so they can change while connected.
PACING = "third_party/xquic/src/transport/xqc_pacing.c"
SEND_CTL = "third_party/xquic/src/transport/xqc_send_ctl.c"
GOV_PROTOS = ("/* Bondtun: the upload limit and follow-% (tools/engine/send_governor.c). */\n"
              "int xqc_bondtun_gov_allows(uint32_t bytes, xqc_usec_t now, uint64_t *delay_us);\n"
              "void xqc_bondtun_gov_on_sent(uint32_t bytes, xqc_usec_t now);\n"
              "void xqc_bondtun_gov_on_acked(uint32_t bytes, xqc_usec_t now);\n")
patch(PACING, "#define XQC_MIN_BURST_NUM (2 * XQC_MSS)\n",
      GOV_PROTOS + "\n#define XQC_MIN_BURST_NUM (2 * XQC_MSS)\n",
      "upload budget: the pacer's view of it")
patch(PACING,
      "xqc_pacing_on_packet_sent(xqc_pacing_t *pacing, uint32_t bytes)\n"
      "{\n"
      "    xqc_usec_t now = xqc_monotonic_timestamp();\n",
      "xqc_pacing_on_packet_sent(xqc_pacing_t *pacing, uint32_t bytes)\n"
      "{\n"
      "    xqc_usec_t now = xqc_monotonic_timestamp();\n"
      "    xqc_bondtun_gov_on_sent(bytes, now);\n",
      "upload budget: what each line sends spends it")
append(PACING, "\n#include <string.h>\n" + open(f"{TOOLS}/engine/send_governor.c").read(),
       "upload budget: the budget itself")
patch(SEND_CTL, '#include "src/common/utils/vint/xqc_variable_len_int.h"\n',
      '#include "src/common/utils/vint/xqc_variable_len_int.h"\n' + GOV_PROTOS,
      "upload budget: the sender's view of it")
patch(SEND_CTL,
      "    if (XQC_CAN_IN_FLIGHT(packet_out->po_frame_types)) {\n"
      "\n"
      "        if (xqc_pacing_is_on(&send_ctl->ctl_pacing)) {\n",
      "    if (XQC_CAN_IN_FLIGHT(packet_out->po_frame_types)) {\n"
      "\n"
      "        /* Bondtun: the upload limit and follow-%, one budget across every line */\n"
      "        uint64_t bt_delay = 0;\n"
      "        xqc_usec_t bt_now = xqc_monotonic_timestamp();\n"
      "        if (!xqc_bondtun_gov_allows(schedule_bytes + packet_out->po_used_size, bt_now,\n"
      "                                    &bt_delay))\n"
      "        {\n"
      "            if (!xqc_timer_is_set(&send_ctl->path_timer_manager, XQC_TIMER_PACING)) {\n"
      "                xqc_timer_update(&send_ctl->path_timer_manager, XQC_TIMER_PACING, bt_now,\n"
      "                                 bt_delay);\n"
      "            }\n"
      "            if (packet_out->po_send_pacing_blk_ts == 0) {\n"
      "                packet_out->po_send_pacing_blk_ts = now;\n"
      "            }\n"
      "            return XQC_FALSE;\n"
      "        }\n"
      "\n"
      "        if (xqc_pacing_is_on(&send_ctl->ctl_pacing)) {\n",
      "upload budget: a packet waits when it is short")
patch(SEND_CTL,
      "    if (first_confirmed_ack\n"
      "        && conn->scheduler_callback != NULL\n",
      "    /* Bondtun: what got through, for follow-% (repeats not counted) */\n"
      "    if (first_confirmed_ack && XQC_CAN_IN_FLIGHT(packet_out->po_frame_types)) {\n"
      "        xqc_bondtun_gov_on_acked(packet_out->po_used_size, now);\n"
      "    }\n"
      "\n"
      "    if (first_confirmed_ack\n"
      "        && conn->scheduler_callback != NULL\n",
      "upload budget: what the server confirms feeds follow-%")
patch("src/mqvpn_conn_settings.c",
      "void mqvpn_bondtun_reset_cc_values(void);\n",
      "void mqvpn_bondtun_reset_cc_values(void);\n"
      "/* The upload limit and follow-% (tools/engine/send_governor.c, kept in xquic). */\n"
      "void xqc_bondtun_set_upload_limit(uint64_t bits_per_sec);\n"
      "void xqc_bondtun_set_follow(uint32_t percent, uint32_t window_ms, uint64_t start_bits_per_sec);\n"
      "void xqc_bondtun_set_upload_burst(uint32_t bytes);\n"
      "void xqc_bondtun_governor_stats(uint64_t *rate_bps, uint64_t *delivered_bps);\n"
      "void xqc_bondtun_gov_forget(void);\n"
      "void mqvpn_bondtun_set_upload_limits(uint64_t limit_bps, uint32_t follow_percent,\n"
      "                                     uint32_t follow_window_ms, uint64_t follow_start_bps,\n"
      "                                     uint32_t burst_bytes);\n"
      "void mqvpn_bondtun_upload_stats(uint64_t *rate_bps, uint64_t *delivered_bps);\n"
      "\n"
      "/* 0 turns each off; window, start and burst 0 keep 1000 ms, 10 Mbit/s and 64 KB. */\n"
      "void\n"
      "mqvpn_bondtun_set_upload_limits(uint64_t limit_bps, uint32_t follow_percent,\n"
      "                                uint32_t follow_window_ms, uint64_t follow_start_bps,\n"
      "                                uint32_t burst_bytes)\n"
      "{\n"
      "    xqc_bondtun_set_upload_limit(limit_bps);\n"
      "    xqc_bondtun_set_follow(follow_percent, follow_window_ms ? follow_window_ms : 1000,\n"
      "                           follow_start_bps ? follow_start_bps : 10000000);\n"
      "    xqc_bondtun_set_upload_burst(burst_bytes ? burst_bytes : 64 * 1024);\n"
      "}\n"
      "\n"
      "/* The upload budget now and what the server confirmed lately, bits a second. */\n"
      "void\n"
      "mqvpn_bondtun_upload_stats(uint64_t *rate_bps, uint64_t *delivered_bps)\n"
      "{\n"
      "    xqc_bondtun_governor_stats(rate_bps, delivered_bps);\n"
      "}\n",
      "upload budget: the engine's setter")
patch("src/mqvpn_conn_settings.c",
      "    out->sndq_packets_used_max =\n",
      "    xqc_bondtun_gov_forget(); /* a new connection starts with nothing confirmed */\n"
      "    out->sndq_packets_used_max =\n",
      "upload budget: a new connection starts fresh")

# 5 and 6 in the engine's Linux shared library (libmqvpn.so, part of a server
# build): it links libxquic.so, which exports only what scripts/xquic.lds lists,
# so the settings and the budget are listed there too.
patch("third_party/xquic/scripts/xquic.lds",
      "    local:\n        *;\n};\n",
      "        xqc_bondtun_bbr2_set;\n"
      "        xqc_bondtun_bbr2_get;\n"
      "        xqc_bondtun_bbr2_base;\n"
      "        xqc_bondtun_bbr2_reset;\n"
      "        xqc_bondtun_bbr_set;\n"
      "        xqc_bondtun_bbr_get;\n"
      "        xqc_bondtun_bbr_base;\n"
      "        xqc_bondtun_bbr_reset;\n"
      "        xqc_bondtun_set_upload_limit;\n"
      "        xqc_bondtun_set_follow;\n"
      "        xqc_bondtun_set_upload_burst;\n"
      "        xqc_bondtun_governor_stats;\n"
      "        xqc_bondtun_gov_forget;\n"
      "    local:\n        *;\n};\n",
      "xquic's shared library exports Bondtun's settings and budget")

# 7. The server's own sending (Linux server only), from /etc/mqvpn/bondtun.conf
# (BONDTUN_CONF overrides the path; tools/engine/server_tuning.c): the same
# [BBR2] and [BBR] numbers as a phone's profile, for the congestion control in
# server.conf, and [Send] for the budget (limit, follow-%), the queues and the
# hold limit on everything the server sends. Read once at start, before the
# server builds its connection settings (mqvpn_server_new); without the file,
# or for what it leaves out, everything stays the engine's own.
LINUX = "src/platform/linux/platform_linux.c"
patch(LINUX,
      "int\nlinux_platform_run_server(const mqvpn_server_cfg_t *cfg)\n{\n",
      "/* Bondtun: the server's own sending (tools/engine/server_tuning.c). */\n"
      "int mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value);\n"
      "void mqvpn_bondtun_set_upload_limits(uint64_t limit_bps, uint32_t follow_percent,\n"
      "                                     uint32_t follow_window_ms, uint64_t follow_start_bps,\n"
      "                                     uint32_t burst_bytes);\n"
      "void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);\n"
      "void mqvpn_bondtun_set_hold_limit(uint32_t packets);\n"
      "static void\n"
      "bondtun_log(const char *msg)\n"
      "{\n"
      "    LOG_INF(\"%s\", msg);\n"
      "}\n"
      "#define BT_SET_CC mqvpn_bondtun_set_cc_value\n"
      "#define BT_SET_LIMITS mqvpn_bondtun_set_upload_limits\n"
      "#define BT_SET_QUEUE mqvpn_bondtun_set_upload_queue\n"
      "#define BT_SET_HOLD mqvpn_bondtun_set_hold_limit\n"
      "#define BT_LOG bondtun_log\n"
      + open(f"{TOOLS}/engine/server_tuning.c").read() +
      "\nint\nlinux_platform_run_server(const mqvpn_server_cfg_t *cfg)\n{\n",
      "server tuning: the file's reader")
patch(LINUX,
      "    /* Create server */\n"
      "    sp.server = mqvpn_server_new(lib_cfg, &cbs, &sp);\n",
      "    /* Bondtun: the server's own sending, from bondtun.conf, before the\n"
      "     * server builds its connection settings */\n"
      "    {\n"
      "        const char *bt = getenv(\"BONDTUN_CONF\");\n"
      "        if (bondtun_server_tuning(bt && *bt ? bt : \"/etc/mqvpn/bondtun.conf\") < 0)\n"
      "            LOG_INF(\"bondtun.conf: none, so the engine's own numbers\");\n"
      "    }\n"
      "\n"
      "    /* Create server */\n"
      "    sp.server = mqvpn_server_new(lib_cfg, &cbs, &sp);\n",
      "server tuning: read before the server is made")

# 8. Congestion "none" on the S26. The engine's iOS and Linux builds include
# xquic's unlimited congestion control; its Android build leaves it out, and
# then the engine quietly runs BBR2 when the profile says none
# (mqvpn_conn_settings.c). Build it in there too.
patch("scripts/build_android.sh",
      "            -DXQC_ENABLE_BBR2=ON \\\n",
      "            -DXQC_ENABLE_BBR2=ON \\\n"
      "            -DXQC_ENABLE_UNLIMITED=ON \\\n",
      "S26: congestion none built in, as on the iPhone and the server")

# 9. A line whose sends are refused. While any other line is attached, a send
# the phone refuses on a line (its socket tied to a network or an interface
# that went away) is retried later on that same line (path_send_dead_retcode),
# so every packet waiting for that line stays there. It never left, so no
# timeout marks the line dead and nothing moves it; only removing the line
# does. The engine now keeps how long each line's sends have been refused
# without one going through, and the iPhone app removes a line refused for a
# second (PathBinder, RelayManager), which moves its waiting data to the
# other lines.
patch("src/path_entry_internal.h",
      "    uint64_t bytes_tx;\n    uint64_t bytes_rx;\n    uint64_t recreate_after_us;\n",
      "    uint64_t bytes_tx;\n    uint64_t bytes_rx;\n"
      "    /* Bondtun (tools/engine-patches.sh 9): when the platform started\n"
      "     * refusing every send on this line, 0 while sends go through. */\n"
      "    uint64_t bt_refused_since_us;\n"
      "    uint64_t recreate_after_us;\n",
      "refused sends: each line keeps when they started")
# The engine's slot oracle (formal/oracle, built with the engine's tests) pins
# path_entry_t's size so that every new field gets classified: this one is
# written by sends only, never by the line state machine, like bytes_tx.
patch("formal/oracle/oracle_abs.h",
      " * 304 is the LP64 size. The pin catches a new field that grows the struct,\n",
      " * 312 is the LP64 size (304 before Bondtun's bt_refused_since_us). The pin\n"
      " * catches a new field that grows the struct,\n",
      "refused sends: the slot oracle's note on the size")
patch("formal/oracle/oracle_abs.h",
      "_Static_assert(sizeof(void *) != 8 || sizeof(path_entry_t) == 304,\n"
      "               \"path_entry_t is no longer 304 bytes (its LP64 size) - classify the new \"\n",
      "_Static_assert(sizeof(void *) != 8 || sizeof(path_entry_t) == 312,\n"
      "               \"path_entry_t is no longer 312 bytes (its LP64 size) - classify the new \"\n",
      "refused sends: the slot oracle knows the new size")
patch("formal/oracle/oracle_abs.h",
      "           x->srtt_ms == y->srtt_ms && x->bytes_tx == y->bytes_tx &&\n"
      "           x->bytes_rx == y->bytes_rx;\n",
      "           x->srtt_ms == y->srtt_ms && x->bytes_tx == y->bytes_tx &&\n"
      "           x->bytes_rx == y->bytes_rx &&\n"
      "           /* Bondtun (tools/engine-patches.sh 9): sends set it, never the FSM */\n"
      "           x->bt_refused_since_us == y->bt_refused_since_us;\n",
      "refused sends: the slot oracle checks the state machine leaves it alone")
patch("src/mqvpn_client.c",
      "    int k = p->ops.send(p->transport_ctx, bufs, n, peer, peerlen);\n"
      "    if (k == 0) {\n",
      "    int k = p->ops.send(p->transport_ctx, bufs, n, peer, peerlen);\n"
      "    /* Bondtun (tools/engine-patches.sh 9): a refused send starts the line's\n"
      "     * refused streak and one that goes through ends it. WOULD_BLOCK (a full\n"
      "     * socket buffer) is the line busy, not refusing: it does neither. */\n"
      "    if (k >= 1) {\n"
      "        p->bt_refused_since_us = 0;\n"
      "    } else if (k != MQVPN_TX_WOULD_BLOCK && p->bt_refused_since_us == 0) {\n"
      "        uint64_t now = client_now_us(c);\n"
      "        p->bt_refused_since_us = now ? now : 1;\n"
      "    }\n"
      "    if (k == 0) {\n",
      "refused sends: counted where every send goes out")
patch("src/mqvpn_client.c",
      "int\nmqvpn_client_get_interest(const mqvpn_client_t *c, mqvpn_interest_t *out)\n{",
      "/* Bondtun (tools/engine-patches.sh 9): how long the platform has refused\n"
      " * every send on this line, in ms; 0 if its last send went through (or it\n"
      " * has sent nothing yet); -1 if there is no such line. Tick thread. */\n"
      "int mqvpn_bondtun_send_refused_ms(mqvpn_client_t *c, mqvpn_path_handle_t path);\n"
      "\n"
      "int\n"
      "mqvpn_bondtun_send_refused_ms(mqvpn_client_t *c, mqvpn_path_handle_t path)\n"
      "{\n"
      "    if (!c) return -1;\n"
      "    const path_entry_t *p = find_path_by_handle(c, path);\n"
      "    if (!p || p->state == PATH_LC_CLOSED_FREE) return -1;\n"
      "    if (!p->bt_refused_since_us) return 0;\n"
      "    uint64_t now = client_now_us(c);\n"
      "    uint64_t ms = now > p->bt_refused_since_us ? (now - p->bt_refused_since_us) / 1000 : 0;\n"
      "    return ms > 0x7fffffffu ? 0x7fffffff : (int)ms;\n"
      "}\n"
      "\n"
      "int\nmqvpn_client_get_interest(const mqvpn_client_t *c, mqvpn_interest_t *out)\n{",
      "refused sends: the apps can ask how long")
patch("tests/test_api.c",
      "\n/* ── Redundant mode: client send path ── */\n",
      open(f"{TOOLS}/engine/test_api_refused_sends.c").read() +
      "\n/* ── Redundant mode: client send path ── */\n",
      "refused sends: the engine's API test")
patch("tests/test_api.c",
      "    run_transport_send_mapping_partial_would_block_zero_bogus();\n",
      "    run_transport_send_mapping_partial_would_block_zero_bogus();\n"
      "    run_bondtun_send_refused_ms_follows_refused_sends();\n",
      "refused sends: the test runs with the others")

# 10. The tunnel's hello looks like Chrome's. Anyone on the path can open a
# QUIC connection's first packets (their keys come from the packet itself) and
# read the TLS hello: the website name (profile sni), the app protocol (h3) and
# the details a fingerprint is made of. Stock, the engine's hello offered P-256
# first and nothing else Chrome sends, so it looked like no browser. Now the
# phones lead with Chrome's key exchange (the post-quantum X25519MLKEM768, then
# X25519, with key shares for both), send GREASE values, put the extensions in
# a new random order on every connection, and offer a GREASE Encrypted Client
# Hello, as Chrome and Google's apps do. tools/engine/carrier_view.c and
# carrier_view.py check it as a carrier sees it.
# P-256 is left out of the phones' list on purpose: a server not yet on this
# engine takes P-256 whenever a phone lists it, and without a P-256 key share
# that takes a HelloRetryRequest, which xquic's server never sends (it holds
# initial-level data until the client hello moves it to handshake keys, which
# a retry never does), so the connection would hang. Without P-256 it takes
# X25519. A server on this engine takes the phone's first choice among
# X25519MLKEM768, X25519 and P-256, so no phone, new or old, needs a retry.
patch("src/mqvpn_client.c",
      "    engine_ssl.ciphers = XQC_TLS_CIPHERS;\n"
      "    engine_ssl.groups = XQC_TLS_GROUPS;\n"
      "\n"
      "    xqc_engine_callback_t engine_cbs = {\n",
      "    engine_ssl.ciphers = XQC_TLS_CIPHERS;\n"
      "    /* Bondtun (tools/engine-patches.sh 10): Chrome's key exchange first; no\n"
      "     * P-256, which an older server would take and then need a retry for */\n"
      "    engine_ssl.groups = \"X25519MLKEM768:X25519:P-384\";\n"
      "\n"
      "    xqc_engine_callback_t engine_cbs = {\n",
      "Chrome's hello: the phones lead with Chrome's key exchange")
TLS_CTX = "third_party/xquic/src/tls/xqc_tls_ctx.c"
patch(TLS_CTX,
      "    if (SSL_CTX_set1_curves_list(ssl_ctx, ctx->cfg.groups) != XQC_SSL_SUCCESS) {\n"
      "        xqc_log(ctx->log, XQC_LOG_ERROR, \"|SSL_CTX_set1_groups_list failed| error info:%s|\", \n"
      "                ERR_error_string(ERR_get_error(), NULL));\n"
      "        goto fail;\n"
      "    }\n"
      "\n"
      "    /* enable session cache */\n",
      "    if (SSL_CTX_set1_curves_list(ssl_ctx, ctx->cfg.groups) != XQC_SSL_SUCCESS) {\n"
      "        xqc_log(ctx->log, XQC_LOG_ERROR, \"|SSL_CTX_set1_groups_list failed| error info:%s|\", \n"
      "                ERR_error_string(ERR_get_error(), NULL));\n"
      "        goto fail;\n"
      "    }\n"
      "\n"
      "#ifdef OPENSSL_IS_BORINGSSL\n"
      "    /* Bondtun (tools/engine-patches.sh 10): GREASE values and a new random\n"
      "     * extension order on every connection, as Chrome sends */\n"
      "    SSL_CTX_set_grease_enabled(ssl_ctx, 1);\n"
      "    SSL_CTX_set_permute_extensions(ssl_ctx, 1);\n"
      "#endif\n"
      "\n"
      "    /* enable session cache */\n",
      "Chrome's hello: GREASE and extensions in random order")
patch(TLS_CTX,
      "    /* set curves list */\n"
      "    if (SSL_CTX_set1_curves_list(ssl_ctx, ctx->cfg.groups) != XQC_SSL_SUCCESS) {\n"
      "        xqc_log(ctx->log, XQC_LOG_ERROR, \"|SSL_CTX_set1_groups_list failed| error info:%s|\",\n"
      "                ERR_error_string(ERR_get_error(), NULL));\n"
      "        goto fail;\n"
      "    }\n",
      "    /* set curves list */\n"
      "    if (SSL_CTX_set1_curves_list(ssl_ctx, ctx->cfg.groups) != XQC_SSL_SUCCESS) {\n"
      "        xqc_log(ctx->log, XQC_LOG_ERROR, \"|SSL_CTX_set1_groups_list failed| error info:%s|\",\n"
      "                ERR_error_string(ERR_get_error(), NULL));\n"
      "        goto fail;\n"
      "    }\n"
      "\n"
      "#ifdef OPENSSL_IS_BORINGSSL\n"
      "    /* Bondtun (tools/engine-patches.sh 10): the client's first choice among\n"
      "     * the first three, so a phone sending X25519MLKEM768 + X25519 (Chrome's\n"
      "     * hello) or one still sending P-256 gets no HelloRetryRequest. */\n"
      "    {\n"
      "        static const uint16_t bt_groups[] = {SSL_GROUP_X25519_MLKEM768, SSL_GROUP_X25519,\n"
      "                                             SSL_GROUP_SECP256R1, SSL_GROUP_SECP384R1,\n"
      "                                             SSL_GROUP_SECP521R1};\n"
      "        static const uint32_t bt_flags[] = {SSL_GROUP_FLAG_EQUAL_PREFERENCE_WITH_NEXT,\n"
      "                                            SSL_GROUP_FLAG_EQUAL_PREFERENCE_WITH_NEXT, 0, 0, 0};\n"
      "        if (!SSL_CTX_set1_group_ids_with_flags(ssl_ctx, bt_groups, bt_flags, 5)) {\n"
      "            xqc_log(ctx->log, XQC_LOG_ERROR, \"|bondtun server groups failed|\");\n"
      "            goto fail;\n"
      "        }\n"
      "    }\n"
      "#endif\n",
      "Chrome's hello: the server takes the phone's first choice")
patch("third_party/xquic/src/tls/xqc_tls.c",
      "    SSL_set_tlsext_host_name(ssl, hostname);\n",
      "    SSL_set_tlsext_host_name(ssl, hostname);\n"
      "#ifdef OPENSSL_IS_BORINGSSL\n"
      "    /* Bondtun (tools/engine-patches.sh 10): a GREASE Encrypted Client Hello,\n"
      "     * as Chrome sends; a server without ECH keys ignores it */\n"
      "    SSL_set_enable_ech_grease(ssl, 1);\n"
      "#endif\n",
      "Chrome's hello: Encrypted Client Hello GREASE")

# 11. Dead connection (profile: dead-after). Stock, a connection whose server
# or every line went silent is given up only after xquic's 120 s idle
# timeout; until then the phone looks connected and nothing moves. The app
# sets the seconds of silence before connecting: the connection then
# advertises that idle timeout (QUIC takes the smaller of both sides', so the
# server uses it too) and sends a keepalive PING every 15 s (xquic's
# ping_on), so a quiet but live connection is never taken for dead. The
# apps allow 20 to 120 s. 0 keeps stock (the server never sets it).
patch("src/mqvpn_conn_settings.c",
      "uint32_t mqvpn_bondtun_hold_packets = 0;\n",
      "uint32_t mqvpn_bondtun_hold_packets = 0;\n"
      "uint32_t mqvpn_bondtun_dead_after_ms = 0;\n"
      "void mqvpn_bondtun_set_dead_after(uint32_t ms);\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_set_dead_after(uint32_t ms)\n"
      "{\n"
      "    mqvpn_bondtun_dead_after_ms = ms;\n"
      "}\n",
      "dead-after: setting")
patch("src/mqvpn_conn_settings.c",
      "    out->idle_time_out = 120000;\n",
      "    out->idle_time_out = mqvpn_bondtun_dead_after_ms ? mqvpn_bondtun_dead_after_ms : 120000;\n"
      "    /* Bondtun (engine-patches.sh 11): keepalives every 15 s, under the\n"
      "     * shortest dead-after (20 s), so a quiet connection stays alive */\n"
      "    if (mqvpn_bondtun_dead_after_ms) out->ping_on = 1;\n",
      "dead-after: the idle timeout and keepalives")

# 12. Borrowed lines only add. A line borrowed from another device (the
# iPhones add it with MQVPN_PATH_FLAG_BACKUP) runs STANDBY under WLB too, not
# only under failover; PATH_STANDBY tells the server. WLB, on the phone for
# uploads and on the server for downloads, treats a STANDBY line as the
# overflow tier: while any of the device's own lines can carry payload, a
# borrowed line takes only what the own lines can't send right now (every own
# line cwnd-blocked), and no flow pins to it; a flow that pinned to one while
# the own lines were down moves back when one returns. With the own lines
# down, the borrowed lines carry everything, shared as usual. Tests: the
# scheduler's own (tools/engine/wlb_overflow_test.c, built in CI from
# server-engine.yml) and the engine's API test of the flag.
patch("src/mqvpn_client.c",
      "static int\n"
      "client_path_is_backup(const mqvpn_client_t *c, const path_entry_t *p, int bootstrap)\n"
      "{\n"
      "    if (!mqvpn_sched_secondary_standby(c->config.scheduler)) return 0;\n",
      "static int\n"
      "client_path_is_backup(const mqvpn_client_t *c, const path_entry_t *p, int bootstrap)\n"
      "{\n"
      "    /* Bondtun (tools/engine-patches.sh 12): under WLB a flagged path (a line\n"
      "     * borrowed from another device) runs STANDBY, which xqc_scheduler_wlb.c\n"
      "     * treats as the overflow tier; PATH_STANDBY tells the server, whose WLB\n"
      "     * does the same for downloads. */\n"
      "    if (c->config.scheduler == MQVPN_SCHED_WLB || c->config.scheduler == MQVPN_SCHED_WLB_UDP_PIN)\n"
      "        return (p->flags & MQVPN_PATH_FLAG_BACKUP) != 0;\n"
      "    if (!mqvpn_sched_secondary_standby(c->config.scheduler)) return 0;\n",
      "borrowed lines only add: a flagged line runs standby under WLB")
patch("tests/test_api.c",
      "TEST(backup_flag_has_no_effect_with_wlb)\n"
      "{\n"
      "    mqvpn_client_t *c = make_sched_test_client(MQVPN_SCHED_WLB);\n"
      "    mqvpn_path_handle_t h0 = add_flagged_path(c, \"eth0\", 0);\n"
      "    mqvpn_path_handle_t h1 = add_flagged_path(c, \"wwan0\", MQVPN_PATH_FLAG_BACKUP);\n"
      "    ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h0, 1), 0);\n"
      "    ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h1, 0), 0);\n"
      "    mqvpn_client_destroy(c);\n"
      "}\n",
      "/* Bondtun (tools/engine-patches.sh 12): under WLB the flag makes a line\n"
      " * the overflow tier (STANDBY), whichever order it was added in; an\n"
      " * unflagged line never is, not even the bootstrap one. */\n"
      "TEST(backup_flag_makes_overflow_with_wlb)\n"
      "{\n"
      "    mqvpn_scheduler_t scheds[] = {MQVPN_SCHED_WLB, MQVPN_SCHED_WLB_UDP_PIN};\n"
      "    for (int i = 0; i < 2; i++) {\n"
      "        mqvpn_client_t *c = make_sched_test_client(scheds[i]);\n"
      "        mqvpn_path_handle_t h0 = add_flagged_path(c, \"eth0\", 0);\n"
      "        mqvpn_path_handle_t h1 = add_flagged_path(c, \"wwan0\", MQVPN_PATH_FLAG_BACKUP);\n"
      "        mqvpn_path_handle_t h2 = add_flagged_path(c, \"eth1\", 0);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h0, 1), 0);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h1, 0), 1);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h1, 1), 1);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h2, 0), 0);\n"
      "        mqvpn_client_destroy(c);\n"
      "    }\n"
      "}\n",
      "borrowed lines only add: the engine's test of the flag under WLB")
patch("tests/test_api.c",
      "    run_backup_flag_has_no_effect_with_wlb();\n",
      "    run_backup_flag_makes_overflow_with_wlb();\n",
      "borrowed lines only add: the flag test runs")
F = "third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c"
patch(F,
      "static xqc_bool_t\n"
      "wlb_path_schedulable(xqc_path_ctx_t *path)\n"
      "{\n"
      "    return wlb_path_transport_ok(path) && !wlb_path_blackholed(path);\n"
      "}\n",
      "static xqc_bool_t\n"
      "wlb_path_schedulable(xqc_path_ctx_t *path)\n"
      "{\n"
      "    return wlb_path_transport_ok(path) && !wlb_path_blackholed(path);\n"
      "}\n"
      "\n"
      "/* Bondtun (tools/engine-patches.sh 12): borrowed lines only add. A STANDBY\n"
      " * line is one borrowed from another device (the phone adds it with\n"
      " * MQVPN_PATH_FLAG_BACKUP; the other end learns it from PATH_STANDBY), and\n"
      " * it is the overflow tier: while any of this device's own lines can carry\n"
      " * payload, a borrowed line only takes what the own lines can't send right\n"
      " * now (all of them cwnd-blocked), and no flow pins to it. With the own\n"
      " * lines down, borrowed lines carry everything as usual. */\n"
      "static xqc_bool_t\n"
      "wlb_path_overflow(xqc_path_ctx_t *path)\n"
      "{\n"
      "    return path->app_path_status == XQC_APP_PATH_STATUS_STANDBY;\n"
      "}\n"
      "\n"
      "static xqc_bool_t\n"
      "wlb_own_line_up(xqc_connection_t *conn)\n"
      "{\n"
      "    xqc_list_head_t *pos, *next;\n"
      "    xqc_list_for_each_safe(pos, next, &conn->conn_paths_list) {\n"
      "        xqc_path_ctx_t *path = xqc_list_entry(pos, xqc_path_ctx_t, path_list);\n"
      "        if (wlb_path_schedulable(path) && !wlb_path_overflow(path)) {\n"
      "            return XQC_TRUE;\n"
      "        }\n"
      "    }\n"
      "    return XQC_FALSE;\n"
      "}\n",
      "borrowed lines only add: which lines are borrowed, and whether an own line is up")

patch(F,
      "    int best = -1;\n"
      "    int64_t best_deficit = INT64_MIN;\n"
      "    int64_t total_weight = 0;\n"
      "    for (int i = 0; i < s->n_paths; i++) {\n"
      "        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);\n"
      "        if (path == NULL) {\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "    int best = -1;\n"
      "    int64_t best_deficit = INT64_MIN;\n"
      "    int64_t total_weight = 0;\n"
      "    /* Bondtun 12: new pins go to own lines while one is up */\n"
      "    xqc_bool_t own = wlb_own_line_up(conn);\n"
      "    for (int i = 0; i < s->n_paths; i++) {\n"
      "        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);\n"
      "        if (path == NULL || (own && wlb_path_overflow(path))) {\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "borrowed lines only add: flows pin to own lines")

patch(F,
      "    int best = -1;\n"
      "    int64_t best_deficit = INT64_MIN;\n"
      "    int64_t total_weight = 0;\n"
      "\n"
      "    for (int i = 0; i < s->n_paths; i++) {\n"
      "        xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);\n"
      "        if (path == NULL) {\n"
      "            continue;\n"
      "        }\n"
      "        if (check_cwnd && !xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].deficit += (int64_t)s->paths[i].weight;\n"
      "        total_weight += (int64_t)s->paths[i].weight;\n"
      "        if (s->paths[i].deficit > best_deficit) {\n"
      "            best_deficit = s->paths[i].deficit;\n"
      "            best = i;\n"
      "        }\n"
      "    }\n",
      "    int best = -1;\n"
      "    int64_t best_deficit = INT64_MIN;\n"
      "    int64_t total_weight = 0;\n"
      "\n"
      "    /* Bondtun 12: own lines first; borrowed lines only once every own line\n"
      "     * is cwnd-blocked (one pass over all lines while no own line is up). */\n"
      "    xqc_bool_t own = wlb_own_line_up(conn);\n"
      "    int tiers = own ? 2 : 1;\n"
      "    for (int tier = 0; tier < tiers && best < 0; tier++) {\n"
      "        best_deficit = INT64_MIN;\n"
      "        total_weight = 0;\n"
      "        for (int i = 0; i < s->n_paths; i++) {\n"
      "            xqc_path_ctx_t *path = wlb_find_path_ctx(conn, s->paths[i].path_id);\n"
      "            if (path == NULL) {\n"
      "                continue;\n"
      "            }\n"
      "            if (own && wlb_path_overflow(path) != (tier == 1)) {\n"
      "                continue;\n"
      "            }\n"
      "            if (check_cwnd && !xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "                continue;\n"
      "            }\n"
      "            s->paths[i].deficit += (int64_t)s->paths[i].weight;\n"
      "            total_weight += (int64_t)s->paths[i].weight;\n"
      "            if (s->paths[i].deficit > best_deficit) {\n"
      "                best_deficit = s->paths[i].deficit;\n"
      "                best = i;\n"
      "            }\n"
      "        }\n"
      "    }\n",
      "borrowed lines only add: packets fill own lines first")

patch(F,
      "static xqc_path_ctx_t *\n"
      "wlb_minrtt_fallback(xqc_connection_t *conn, xqc_packet_out_t *packet_out,\n"
      "                     int check_cwnd, int reinject, xqc_bool_t *cc_blocked)\n"
      "{\n",
      "/* Bondtun 12: which lines a MinRTT pick may use. */\n"
      "typedef enum {\n"
      "    WLB_BT_ANY_LINE = 0,\n"
      "    WLB_BT_OWN_LINES,\n"
      "    WLB_BT_BORROWED_LINES,\n"
      "} wlb_bt_lines_t;\n"
      "\n"
      "static xqc_path_ctx_t *\n"
      "wlb_minrtt_pick(xqc_connection_t *conn, xqc_packet_out_t *packet_out,\n"
      "                int check_cwnd, int reinject, xqc_bool_t *cc_blocked,\n"
      "                wlb_bt_lines_t lines);\n"
      "\n"
      "/* Bondtun 12: own lines first, borrowed lines once every own line is\n"
      " * full, every line while no own line is up. */\n"
      "static xqc_path_ctx_t *\n"
      "wlb_minrtt_fallback(xqc_connection_t *conn, xqc_packet_out_t *packet_out,\n"
      "                     int check_cwnd, int reinject, xqc_bool_t *cc_blocked)\n"
      "{\n"
      "    if (!wlb_own_line_up(conn)) {\n"
      "        return wlb_minrtt_pick(conn, packet_out, check_cwnd, reinject, cc_blocked,\n"
      "                               WLB_BT_ANY_LINE);\n"
      "    }\n"
      "    xqc_path_ctx_t *path = wlb_minrtt_pick(conn, packet_out, check_cwnd, reinject,\n"
      "                                           cc_blocked, WLB_BT_OWN_LINES);\n"
      "    if (path != NULL) {\n"
      "        return path;\n"
      "    }\n"
      "    xqc_bool_t own_full = cc_blocked ? *cc_blocked : XQC_FALSE;\n"
      "    path = wlb_minrtt_pick(conn, packet_out, check_cwnd, reinject, cc_blocked,\n"
      "                           WLB_BT_BORROWED_LINES);\n"
      "    if (path == NULL && cc_blocked && own_full) {\n"
      "        *cc_blocked = XQC_TRUE;\n"
      "    }\n"
      "    return path;\n"
      "}\n"
      "\n"
      "static xqc_path_ctx_t *\n"
      "wlb_minrtt_pick(xqc_connection_t *conn, xqc_packet_out_t *packet_out,\n"
      "                int check_cwnd, int reinject, xqc_bool_t *cc_blocked,\n"
      "                wlb_bt_lines_t lines)\n"
      "{\n",
      "borrowed lines only add: MinRTT picks own lines first")

patch(F,
      "        if (path->path_state != XQC_PATH_STATE_ACTIVE\n"
      "            || path->app_path_status == XQC_APP_PATH_STATUS_FROZEN\n"
      "            || (path->path_flag & XQC_PATH_FLAG_SOCKET_ERROR)\n"
      "            || (reinject && (packet_out->po_path_id == path->path_id)))\n"
      "        {\n"
      "            continue;\n"
      "        }\n",
      "        if (path->path_state != XQC_PATH_STATE_ACTIVE\n"
      "            || path->app_path_status == XQC_APP_PATH_STATUS_FROZEN\n"
      "            || (path->path_flag & XQC_PATH_FLAG_SOCKET_ERROR)\n"
      "            || (reinject && (packet_out->po_path_id == path->path_id)))\n"
      "        {\n"
      "            continue;\n"
      "        }\n"
      "        if ((lines == WLB_BT_OWN_LINES && wlb_path_overflow(path))\n"
      "            || (lines == WLB_BT_BORROWED_LINES && !wlb_path_overflow(path)))\n"
      "        {\n"
      "            continue;\n"
      "        }\n",
      "borrowed lines only add: MinRTT keeps to the lines asked for")

patch(F,
      "        if (entry) {\n"
      "            xqc_path_ctx_t *path = wlb_find_path_ctx(conn, entry->path_id);\n",
      "        if (entry) {\n"
      "            xqc_path_ctx_t *path = wlb_find_path_ctx(conn, entry->path_id);\n"
      "\n"
      "            /* Bondtun 12: a flow that pinned to a borrowed line while this\n"
      "             * device's own lines were down moves back once one is up. */\n"
      "            if (path != NULL && wlb_path_overflow(path) && wlb_own_line_up(conn)) {\n"
      "                xqc_log(conn->log, XQC_LOG_INFO,\n"
      "                        \"|wlb|flow_evict|reason:own_line_back|flow:%ui|path:%ui|\",\n"
      "                        packet_out->po_flow_hash, entry->path_id);\n"
      "                path = NULL;\n"
      "            }\n",
      "borrowed lines only add: flows on borrowed lines go back to own ones")

patch(F,
      "        xqc_path_ctx_t *rpath = wlb_find_path_ctx(conn, s->recovery_prefer_path_id);\n"
      "        if (rpath && xqc_scheduler_check_path_can_send(rpath, packet_out, check_cwnd)) {\n",
      "        xqc_path_ctx_t *rpath = wlb_find_path_ctx(conn, s->recovery_prefer_path_id);\n"
      "        /* Bondtun 12: a returning borrowed line gets no pins while an own line is up */\n"
      "        if (rpath && wlb_path_overflow(rpath) && wlb_own_line_up(conn)) {\n"
      "            rpath = NULL;\n"
      "        }\n"
      "        if (rpath && xqc_scheduler_check_path_can_send(rpath, packet_out, check_cwnd)) {\n",
      "borrowed lines only add: a returning borrowed line isn't preferred")
BT_WLB_TESTS = [
    ("bt_borrowed_waits_while_own_has_room", "xqc_test_wlb_bt_borrowed_waits_while_own_has_room"),
    ("bt_borrowed_takes_the_overflow", "xqc_test_wlb_bt_borrowed_takes_the_overflow"),
    ("bt_own_lines_fill_before_borrowed", "xqc_test_wlb_bt_own_lines_fill_before_borrowed"),
    ("bt_borrowed_carry_all_until_own_returns", "xqc_test_wlb_bt_borrowed_carry_all_until_own_returns"),
    ("bt_only_borrowed_lines_share", "xqc_test_wlb_bt_only_borrowed_lines_share"),
]
patch("third_party/xquic/tests/unittest/xqc_wlb_test.c",
      "/* ───────────────────────── tests ───────────────────────── */\n",
      open(f"{TOOLS}/engine/wlb_overflow_test.c").read() +
      "\n/* ───────────────────────── tests ───────────────────────── */\n",
      "borrowed lines only add: the scheduler's tests")
patch("third_party/xquic/tests/unittest/xqc_wlb_test.h",
      "void xqc_test_wlb_duplicate_ack_counts_application_once(void);\n",
      "void xqc_test_wlb_duplicate_ack_counts_application_once(void);\n" +
      "".join(f"void {fn}(void);\n" for _, fn in BT_WLB_TESTS),
      "borrowed lines only add: the tests are declared")
patch("third_party/xquic/tests/unittest/xqc_wlb_test_main.c",
      "                               xqc_test_wlb_duplicate_ack_counts_application_once))\n",
      "                               xqc_test_wlb_duplicate_ack_counts_application_once)\n" +
      "".join(f"        || NULL == CU_add_test(s, \"{name}\",\n                               {fn})\n"
              for name, fn in BT_WLB_TESTS[:-1]) +
      f"        || NULL == CU_add_test(s, \"{BT_WLB_TESTS[-1][0]}\",\n                               {BT_WLB_TESTS[-1][1]}))\n",
      "borrowed lines only add: the tests run with the others")
PY
