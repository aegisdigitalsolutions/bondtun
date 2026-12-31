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

# Every setter puts the server's own set back first, in case one phone's set
# is in force (section 13, tools/engine/cc_conn.c).
KNOBS_C = ("void xqc_bondtun_cc_load(const void *p);\n"
           "#define BT_CC_LOAD_DEFAULTS() xqc_bondtun_cc_load(NULL)\n"
           + open(f"{TOOLS}/engine/cc_knobs.c").read()
           + "\n#undef BT_CC_LOAD_DEFAULTS\n")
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
# sets the seconds of silence before the phone gives up (20 to 120 s; 0 keeps
# stock) and a keepalive PING goes out every 15 s (xquic's ping_on), so a
# quiet but live connection is never taken for dead.
# The phone keeps that rule itself (tools/engine/keep_session.c), and both
# sides advertise a long idle timeout instead (QUIC uses the smaller of the
# two): the server holds a phone's session for 30 minutes of silence, so an
# iPhone that sleeps (iOS stops its keepalives while asleep) finds its session
# still there on wake instead of reconnecting from scratch. Back from sleep,
# the phone PINGs at once and reconnects within 3 s if nothing answers. A
# phone or client that doesn't set dead-after keeps stock's 120 s.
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
      "    /* Bondtun (engine-patches.sh 11): the server holds a session through a\n"
      "     * phone's sleep (30 min); a phone with dead-after set advertises the\n"
      "     * same and judges the connection itself (keep_session.c), with a\n"
      "     * keepalive every 15 s, under the shortest dead-after (20 s). */\n"
      "    out->idle_time_out = (in->is_server || mqvpn_bondtun_dead_after_ms) ? 1800000 : 120000;\n"
      "    if (!in->is_server && mqvpn_bondtun_dead_after_ms) out->ping_on = 1;\n",
      "dead-after: the server holds sleeping phones, keepalives")
patch("src/mqvpn_client.c",
      "/* ─── Tick ─── */\n",
      "/* Bondtun (engine-patches.sh 11): the phone's own dead-after and wake\n"
      " * check (tools/engine/keep_session.c). */\n"
      + open(f"{TOOLS}/engine/keep_session.c").read().replace("#include <stdint.h>\n", "") +
      "\nextern uint32_t mqvpn_bondtun_dead_after_ms;\n"
      "static bt_keep_t bt_keep;\n"
      "static uint64_t bt_keep_look_us;\n"
      "\n"
      "static void\n"
      "tick_bondtun_keep(mqvpn_client_t *c)\n"
      "{\n"
      "    if (!mqvpn_bondtun_dead_after_ms || c->shutting_down || !c->engine || !c->conn ||\n"
      "        c->state != MQVPN_STATE_ESTABLISHED) {\n"
      "        bt_keep.conn = NULL;\n"
      "        return;\n"
      "    }\n"
      "    uint64_t now = client_now_us(c);\n"
      "    if (bt_keep.conn == c->conn && now >= bt_keep_look_us && now - bt_keep_look_us < 250000)\n"
      "        return; /* four looks a second are plenty */\n"
      "    bt_keep_look_us = now;\n"
      "    xqc_conn_stats_t st = xqc_conn_get_stats(c->engine, &c->conn->cid);\n"
      "    free(st.paths_info);\n"
      "    uint64_t dead_us = (uint64_t)mqvpn_bondtun_dead_after_ms * 1000;\n"
      "    switch (bt_keep_tick(&bt_keep, c->conn, now, st.recv_count, dead_us, 3000000)) {\n"
      "    case BT_KEEP_PING:\n"
      "        LOG_I(c, \"back from sleep: asking the server if the session is still there\");\n"
      "        xqc_conn_send_ping(c->engine, &c->conn->cid, NULL);\n"
      "        break;\n"
      "    case BT_KEEP_CLOSE:\n"
      "        LOG_W(c, \"nothing from the server for %u s awake (or after sleep): reconnecting\",\n"
      "              mqvpn_bondtun_dead_after_ms / 1000);\n"
      "        bt_keep.conn = NULL;\n"
      "        xqc_h3_conn_close(c->engine, &c->conn->cid);\n"
      "        break;\n"
      "    default:\n"
      "        break;\n"
      "    }\n"
      "}\n"
      "\n"
      "/* ─── Tick ─── */\n",
      "dead-after: the phone's own check, and the wake probe")
patch("src/mqvpn_client.c",
      "    tick_reconnect(c);\n",
      "    tick_reconnect(c);\n"
      "    tick_bondtun_keep(c);\n",
      "dead-after: checked every tick")

# 12. The server's BBR2 / BBR numbers, live (tools/engine/control_cc.c): two
# control-API commands, bondtun_get_cc and bondtun_set_cc, so
# tools/bondtun-tune.py can change a number while phones stay connected
# instead of restarting the server. The control API listens on 127.0.0.1 only.
CTRL = "src/platform/linux/control_socket.c"
patch(CTRL,
      ' *   {"cmd":"get_reorder_stats"}\n',
      ' *   {"cmd":"get_reorder_stats"}\n'
      ' *   {"cmd":"bondtun_get_cc","algo":"bbr2","name":"cwnd-gain"}   (Bondtun)\n'
      ' *   {"cmd":"bondtun_set_cc","algo":"bbr2","name":"cwnd-gain","value":3}\n',
      "live BBR numbers: listed in the control API's header")
patch(CTRL,
      "/* Commands take the whole socket context, not just the server handle: some\n",
      open(f"{TOOLS}/engine/control_cc.c").read() + "\n"
      "/* Commands take the whole socket context, not just the server handle: some\n",
      "live BBR numbers: the commands")
patch(CTRL,
      '    {"get_reorder_stats", ctrl_cmd_get_reorder_stats},\n};\n',
      '    {"get_reorder_stats", ctrl_cmd_get_reorder_stats},\n'
      '    {"bondtun_get_cc", ctrl_cmd_bondtun_get_cc},\n'
      '    {"bondtun_set_cc", ctrl_cmd_bondtun_set_cc},\n};\n',
      "live BBR numbers: in the dispatch table")

# 13. "Ask the server to match" carries the phone's BBR2 / BBR numbers too
# (tools/engine/cc_conn.c). The phone sends the numbers its profile sets in a
# bondtun-cc request header; the server runs that phone's connection on them
# (its own for the rest) and answers in a bondtun-cc response header which it
# used and which it refused (unknown to this server, or physically
# impossible), so the app can show it. xquic keeps one set per program, so
# every call into a connection's congestion control first puts that
# connection's set in force (xqc_bt_cc); one phone's numbers never reach
# another's. With the switch off, or on an older server, nothing changes.
import glob
XQ = "third_party/xquic/src"
patch(f"{XQ}/transport/xqc_conn.h",
      "struct xqc_connection_s {\n    xqc_conn_settings_t             conn_settings;\n",
      "struct xqc_connection_s {\n    xqc_conn_settings_t             conn_settings;\n"
      "    /* Bondtun 13: this connection's own BBR numbers (cc_conn.c), or NULL */\n"
      "    void                           *bt_cc_knobs;\n",
      "per-phone numbers: the connection keeps its set")
patch(f"{XQ}/transport/xqc_send_ctl.h",
      "} xqc_send_ctl_t;\n",
      "} xqc_send_ctl_t;\n\n"
      "/* Bondtun 13 (cc_conn.c): the congestion control, with this connection's\n"
      " * own numbers in force. */\n"
      "const xqc_cong_ctrl_callback_t *xqc_bt_cc(xqc_send_ctl_t *ctl);\n"
      "void xqc_bondtun_cc_load(const void *p);\n"
      "void xqc_bondtun_cc_forget(const void *p);\n",
      "per-phone numbers: the accessor")
n_sites = 0
for path in sorted(glob.glob(f"{E}/{XQ}/**/*.c", recursive=True)):
    src = open(path).read()
    new, k1 = re.subn(r"\bpath->path_send_ctl->ctl_cong_callback->", "xqc_bt_cc(path->path_send_ctl)->", src)
    new, k2 = re.subn(r"(?<![\w>])(send_ctl|ctl)->ctl_cong_callback->", r"xqc_bt_cc(\1)->", new)
    if k1 + k2:
        open(path, "w").write(new)
        n_sites += k1 + k2
if n_sites != 70:
    print(f"::error::engine-patches: per-phone numbers: {n_sites} congestion calls found, expected 70")
    sys.exit(1)
print(f"engine-patches: per-phone numbers: every congestion call goes through xqc_bt_cc ({n_sites})")
append(f"{XQ}/transport/xqc_send_ctl.c",
       "\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n"
       "#ifndef XQC_EXPORT_PUBLIC_API\n#  define XQC_EXPORT_PUBLIC_API\n#endif\n"
       + open(f"{TOOLS}/engine/cc_conn.c").read(),
       "per-phone numbers: the sets")
patch(f"{XQ}/transport/xqc_conn.c",
      "    if (xc->conn_pool) {\n        xqc_destroy_pool(xc->conn_pool);\n",
      "    xqc_bondtun_cc_forget(xc->bt_cc_knobs); /* Bondtun 13: its set goes with it */\n"
      "    if (xc->conn_pool) {\n        xqc_destroy_pool(xc->conn_pool);\n",
      "per-phone numbers: a closed connection's set goes")
patch("third_party/xquic/scripts/xquic.lds",
      "        xqc_bondtun_bbr2_set;\n",
      "        xqc_bondtun_bbr2_set;\n"
      "        xqc_bondtun_conn_set_cc;\n"
      "        xqc_bondtun_cc_describe;\n",
      "per-phone numbers: exported")

# The phone: the header, and the server's answer kept for the app.
CLI = "src/mqvpn_client.c"
patch(CLI,
      "    int has_peer_sched;\n    int peer_sched;\n",
      "    int has_peer_sched;\n    int peer_sched;\n"
      "    /* Bondtun 13: the server's bondtun-cc answer (\"\": none) */\n"
      "    char bt_cc_echo[512];\n",
      "per-phone numbers: the phone keeps the answer")
patch(CLI,
      "    xqc_http_header_t hdrs[9] = {\n",
      "    char bt_cc[2048]; /* Bondtun 13: this phone's numbers for the server */\n"
      "    xqc_http_header_t hdrs[10] = {\n",
      "per-phone numbers: room for the header")
patch(CLI,
      "        hdrs[hdr_count].flags = 0;\n"
      "        hdr_count++;\n"
      "        c->hold_extra_paths = 1;\n"
      "    }\n"
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 9};\n",
      "        hdrs[hdr_count].flags = 0;\n"
      "        hdr_count++;\n"
      "        c->hold_extra_paths = 1;\n"
      "        /* Bondtun 13: and the numbers the profile sets, for this phone only */\n"
      "        int bt_n = xqc_bondtun_cc_describe(bt_cc, sizeof bt_cc);\n"
      "        if (bt_n > 0) {\n"
      "            hdrs[hdr_count].name = (struct iovec){.iov_base = \"bondtun-cc\", .iov_len = 10};\n"
      "            hdrs[hdr_count].value = (struct iovec){.iov_base = bt_cc, .iov_len = (size_t)bt_n};\n"
      "            hdrs[hdr_count].flags = 0;\n"
      "            hdr_count++;\n"
      "            LOG_I(c, \"asking the server to match: %s\", bt_cc);\n"
      "        }\n"
      "    }\n"
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 10};\n",
      "per-phone numbers: the phone sends them")
patch(CLI,
      "            sched_echo = mqvpn_sched_from_name_n(h->value.iov_base, h->value.iov_len);\n"
      "        }\n",
      "            sched_echo = mqvpn_sched_from_name_n(h->value.iov_base, h->value.iov_len);\n"
      "        }\n"
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n"
      "            size_t bn = h->value.iov_len < sizeof conn->bt_cc_echo - 1\n"
      "                            ? h->value.iov_len : sizeof conn->bt_cc_echo - 1;\n"
      "            memcpy(conn->bt_cc_echo, h->value.iov_base, bn);\n"
      "            conn->bt_cc_echo[bn] = '\\0';\n"
      "            LOG_I(c, \"server's numbers for this phone: %s\", conn->bt_cc_echo);\n"
      "        }\n",
      "per-phone numbers: the phone reads the answer")
patch(CLI,
      "mqvpn_client_test_conn_peer_sched(mqvpn_client_t *c, int *out_sched)\n",
      "mqvpn_client_test_conn_peer_sched(mqvpn_client_t *c, int *out_sched);\n\n"
      "/* Bondtun 13: the server's bondtun-cc answer on this connection, into\n"
      " * buf: \"used=N;refused=algo.key:why,...\", \"\" when the server sent none.\n"
      " * Returns its length, or -1 with no connection. */\n"
      "MQVPN_API int\n"
      "mqvpn_client_bondtun_cc_echo(mqvpn_client_t *c, char *buf, size_t len)\n"
      "{\n"
      "    if (!c || !buf || !len) return -1;\n"
      "    buf[0] = '\\0';\n"
      "    if (!c->conn) return -1;\n"
      "    snprintf(buf, len, \"%s\", c->conn->bt_cc_echo);\n"
      "    return (int)strlen(buf);\n"
      "}\n\n"
      "int\n"
      "mqvpn_client_test_conn_peer_sched(mqvpn_client_t *c, int *out_sched)\n",
      "per-phone numbers: the app asks for the answer")
patch("include/libmqvpn.h",
      "MQVPN_API int mqvpn_client_disconnect(mqvpn_client_t *client);\n",
      "MQVPN_API int mqvpn_client_disconnect(mqvpn_client_t *client);\n"
      "/* Bondtun: the server's answer to \"ask the server to match\" for the BBR\n"
      " * numbers: \"used=N;refused=algo.key:why,...\" (why: unknown, impossible),\n"
      " * \"\" when it sent none (an older server, or the switch off). */\n"
      "MQVPN_API int mqvpn_client_bondtun_cc_echo(mqvpn_client_t *client, char *buf, size_t len);\n"
      "/* Bondtun: the numbers this phone's profile sets, as sent (algo.key=value;...). */\n"
      "int xqc_bondtun_cc_describe(char *buf, size_t len);\n",
      "per-phone numbers: in the public header")

# The server: read, apply to this connection, answer.
SVRI = "src/mqvpn_server_internal.h"
patch(SVRI,
      "} svr_req_headers_t;\n",
      "    /* Bondtun 13: the phone's own BBR numbers (bondtun-cc), not owned */\n"
      "    const char *bt_cc;\n"
      "    size_t bt_cc_len;\n"
      "} svr_req_headers_t;\n",
      "per-phone numbers: the request's header")
patch("src/mqvpn_server.c",
      "        /* §19.3: client advertised mqvpn-reorder → it supports the shim. */\n",
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n"
      "            out->bt_cc = (const char *)h->value.iov_base;\n"
      "            out->bt_cc_len = h->value.iov_len;\n"
      "        }\n"
      "        /* §19.3: client advertised mqvpn-reorder → it supports the shim. */\n",
      "per-phone numbers: the server reads the header")
patch("src/mqvpn_server.c",
      "    svr_negotiate_scheduler(s, conn, req_hdrs);\n\n"
      "    /* 1. Send 200 response headers */\n"
      "    xqc_http_header_t resp_hdrs[4] = {\n",
      "    svr_negotiate_scheduler(s, conn, req_hdrs);\n\n"
      "    /* Bondtun 13: the phone's own BBR numbers, for its connection only */\n"
      "    char bt_cc_report[1100] = \"\";\n"
      "    if (req_hdrs->bt_cc && s->config.allow_client_scheduler) {\n"
      "        int used = xqc_bondtun_conn_set_cc(xqc_h3_conn_get_xqc_conn(conn->h3_conn),\n"
      "                                           req_hdrs->bt_cc, req_hdrs->bt_cc_len,\n"
      "                                           bt_cc_report, sizeof bt_cc_report);\n"
      "        LOG_I(s, \"phone's own numbers: %d in use, %s (user=%s)\", used < 0 ? 0 : used,\n"
      "              bt_cc_report, conn->username);\n"
      "    } else if (req_hdrs->bt_cc) {\n"
      "        snprintf(bt_cc_report, sizeof bt_cc_report, \"used=0;refused=all:not-allowed\");\n"
      "    }\n\n"
      "    /* 1. Send 200 response headers */\n"
      "    xqc_http_header_t resp_hdrs[5] = {\n",
      "per-phone numbers: the server applies them")
patch("src/mqvpn_server.c",
      "    resp_hdrs[resp_count].flags = 0;\n"
      "    resp_count++;\n"
      "    xqc_http_headers_t hdrs = {\n"
      "        .headers = resp_hdrs,\n"
      "        .count = resp_count,\n"
      "        .capacity = 4,\n"
      "    };\n",
      "    resp_hdrs[resp_count].flags = 0;\n"
      "    resp_count++;\n"
      "    if (bt_cc_report[0]) {\n"
      "        resp_hdrs[resp_count].name = (struct iovec){.iov_base = \"bondtun-cc\", .iov_len = 10};\n"
      "        resp_hdrs[resp_count].value =\n"
      "            (struct iovec){.iov_base = bt_cc_report, .iov_len = strlen(bt_cc_report)};\n"
      "        resp_hdrs[resp_count].flags = 0;\n"
      "        resp_count++;\n"
      "    }\n"
      "    xqc_http_headers_t hdrs = {\n"
      "        .headers = resp_hdrs,\n"
      "        .count = resp_count,\n"
      "        .capacity = 5,\n"
      "    };\n",
      "per-phone numbers: the server answers")
patch("src/mqvpn_server.c",
      "static void svr_negotiate_scheduler(mqvpn_server_t *s, svr_conn_t *conn,\n",
      "/* Bondtun 13 (xquic, tools/engine/cc_conn.c). */\n"
      "int xqc_bondtun_conn_set_cc(xqc_connection_t *conn, const char *text, size_t text_len,\n"
      "                            char *report, size_t report_len);\n"
      "static void svr_negotiate_scheduler(mqvpn_server_t *s, svr_conn_t *conn,\n",
      "per-phone numbers: the server's declaration")

# 16. Upload data stuck on a line that can barely send. In the TCP lane each
# connection is one ordered stream over all lines, and stock fills every line
# that has room. A cell that downloads fine and can hardly send takes seconds
# to pass on what it was given, and everything sent after it on the good line
# waits at the server: a second line made uploads slower than the good one
# alone. Now a phone sends such data again on the better line, once and before
# new data, and keeps new upload data off the slow line but for one packet at a
# time, which shows when it recovers. It judges a line by its answers and by
# how fast it passes on what it has. The TCP lane's uploads only: calls and
# other packets are placed as before, and a server's sending is unchanged.
# With reinjection set in the profile, that does the sending again instead.
# Profile: rescue-uploads.
# tools/engine/stuck_upload.c, stuck_upload_test.c.
append("third_party/xquic/src/transport/xqc_reinjection.c",
       open(f"{TOOLS}/engine/stuck_upload.c").read(),
       "stuck uploads: sent again on a better line")
patch("third_party/xquic/src/transport/xqc_send_ctl.h",
      "    xqc_usec_t                  ctl_first_rtt_sample_time;",
      "    /* Bondtun (tools/engine-patches.sh 16): what the line passes on */\n"
      "    xqc_usec_t                  ctl_bt_look_us;\n"
      "    uint64_t                    ctl_bt_look_inflight;\n"
      "    uint64_t                    ctl_bt_look_delivered;\n"
      "    xqc_usec_t                  ctl_bt_drain_us;\n\n"
      "    xqc_usec_t                  ctl_first_rtt_sample_time;",
      "stuck uploads: each line keeps what it passes on")
patch("third_party/xquic/src/transport/xqc_reinjection.h",
      "#define XQC_MP_PKT_REINJECTED(po)",
      "/* Bondtun (tools/engine-patches.sh 16) */\n"
      "xqc_path_ctx_t *xqc_bt_better_path(xqc_path_ctx_t *best, xqc_path_ctx_t *path);\n"
      "xqc_bool_t xqc_bt_keep_upload_off(xqc_connection_t *conn, xqc_path_ctx_t *path,\n"
      "    xqc_path_ctx_t *best);\n"
      "void xqc_bt_rescue_stuck_upload(xqc_connection_t *conn);\n\n"
      "#define XQC_MP_PKT_REINJECTED(po)",
      "stuck uploads: declared")
patch("third_party/xquic/src/transport/xqc_conn.c",
      "    /* try to reinject unacked packets if paths still have cwnd */\n",
      "    xqc_bt_rescue_stuck_upload(conn); /* Bondtun 16: before new data */\n\n"
      "    /* try to reinject unacked packets if paths still have cwnd */\n",
      "stuck uploads: looked for before new data goes out")
patch("third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c",
      '#include "src/transport/xqc_multipath.h"\n',
      '#include "src/transport/xqc_multipath.h"\n'
      '#include "src/transport/xqc_reinjection.h"\n',
      "stuck uploads: the scheduler can ask")
patch("third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c",
      "    xqc_bool_t reached_cwnd_check = XQC_FALSE;\n",
      "    xqc_bool_t reached_cwnd_check = XQC_FALSE;\n"
      "    xqc_path_ctx_t *bt_best = NULL; /* Bondtun 16: with room or without */\n",
      "stuck uploads: the best line for this packet")
patch("third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c",
      "        if (!xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "            continue;\n"
      "        }\n\n"
      "        if (cc_blocked) {\n",
      "        bt_best = xqc_bt_better_path(bt_best, path);\n"
      "        if (!xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "            continue;\n"
      "        }\n\n"
      "        if (cc_blocked) {\n",
      "stuck uploads: among the lines it may use")
patch("third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c",
      "            best_srtt = srtt;\n"
      "            best_path = path;\n"
      "        }\n"
      "    }\n"
      "    return best_path;\n",
      "            best_srtt = srtt;\n"
      "            best_path = path;\n"
      "        }\n"
      "    }\n\n"
      "    /* Bondtun 16: upload data takes the good line, or waits for it, rather\n"
      "     * than go on a slow one */\n"
      "    if (best_path && !reinject && check_cwnd\n"
      "        && (packet_out->po_frame_types & XQC_FRAME_BIT_STREAM)\n"
      "        && xqc_bt_keep_upload_off(conn, best_path, bt_best))\n"
      "    {\n"
      "        if (xqc_scheduler_check_path_can_send(bt_best, packet_out, check_cwnd)) {\n"
      "            return bt_best;\n"
      "        }\n"
      "        if (cc_blocked) {\n"
      "            *cc_blocked = XQC_TRUE;\n"
      "        }\n"
      "        return NULL;\n"
      "    }\n"
      "    return best_path;\n",
      "stuck uploads: new data keeps off a slow line")

patch("third_party/xquic/scripts/xquic.lds",
      "        xqc_bondtun_bbr2_set;\n",
      "        xqc_bondtun_bbr2_set;\n"
      "        xqc_bondtun_set_rescue_uploads;\n",
      "stuck uploads: the switch")

# 14. A line that comes back. Stock, once any line has been lost, a line that
# returns (or a new one) wipes every flow's place, and for a second each
# running flow is placed again, on the returned line whenever it can send:
# calls and downloads that were fine where they were all jump to it, and stay
# there even if it is the slowest line. Now a flow keeps its line. New flows
# start on the returned line, and so does heavy traffic (32 KB/s or more) that
# had lost its own line: without that, a download knocked off a fast line would
# sit on the slow one until it ends. A call that had to move stays where it
# is, so it moves once, not twice. A flow whose line died still moves at once.
# This covers what the scheduler places by flow (UDP, and TCP outside the TCP
# lane), on the phone and the server; tools/engine/line_return_test.c.
WLB = "third_party/xquic/src/transport/scheduler/xqc_scheduler_wlb.c"
patch(WLB,
      "    uint64_t    last_ts;    /* last-used timestamp (usec) */\n"
      "} wlb_flow_entry_t;\n",
      "    uint64_t    last_ts;    /* last-used timestamp (usec) */\n"
      "    /* Bondtun (tools/engine-patches.sh 14) */\n"
      "    uint64_t    bytes;      /* sent on its path since the last sweep */\n"
      "    xqc_bool_t  displaced;  /* its path was lost; it runs on another */\n"
      "} wlb_flow_entry_t;\n"
      "/* Per sweep (a second): a voice call sends about 13 KB. */\n"
      "#define WLB_BT_HEAVY_BYTES 32000\n",
      "a returned line: a flow knows its line was lost")
patch(WLB,
      "    slot->hash    = hash;\n",
      "    if (slot->hash != hash) {\n"
      "        slot->bytes = 0;\n"
      "        slot->displaced = XQC_FALSE;\n"
      "    }\n"
      "    slot->hash    = hash;\n",
      "a returned line: a new flow starts clean")
patch(WLB,
      "        if (has_new_path) {\n"
      "            /* Re-pin active flows after path recovery so throughput can climb\n"
      "             * back to the restored path capacity without waiting for idle/loss. */\n"
      "            e->hash = WLB_FLOW_TOMBSTONE;\n"
      "            continue;\n"
      "        }\n",
      "        /* Bondtun 14: only heavy flows that had lost their path are placed\n"
      "         * again; every other running flow stays where it is. */\n"
      "        uint64_t bytes = e->bytes;\n"
      "        e->bytes = 0;\n"
      "        if (has_new_path && e->displaced) {\n"
      "            e->displaced = XQC_FALSE;\n"
      "            if (bytes >= WLB_BT_HEAVY_BYTES) {\n"
      "                e->hash = WLB_FLOW_TOMBSTONE;\n"
      "                continue;\n"
      "            }\n"
      "        }\n",
      "a returned line: running flows keep their line")
patch(WLB,
      "            /* Path gone or no longer schedulable (wlb_path_schedulable)\n"
      "             * \u2192 evict immediately */\n"
      "            e->hash = WLB_FLOW_TOMBSTONE;\n",
      "            /* Path gone or no longer schedulable (wlb_path_schedulable):\n"
      "             * the flow's next packet places it on another (Bondtun 14) */\n"
      "            e->displaced = XQC_TRUE;\n",
      "a returned line: the sweep marks flows whose line was lost")
patch(WLB,
      "                        packet_out->po_flow_hash, entry->path_id);\n"
      "                entry->hash = WLB_FLOW_TOMBSTONE;\n",
      "                        packet_out->po_flow_hash, entry->path_id);\n"
      "                entry->displaced = XQC_TRUE; /* placed again below (Bondtun 14) */\n",
      "a returned line: so does the flow's next packet")
patch(WLB,
      "    if (pin_flow && !in_recovery_grace) {\n"
      "        wlb_flow_entry_t *entry",
      "    if (pin_flow) { /* Bondtun 14: also right after a path returned */\n"
      "        wlb_flow_entry_t *entry",
      "a returned line: only flows without a line start on it")
patch(WLB,
      "                entry->last_ts = now_us;\n",
      "                entry->last_ts = now_us;\n"
      "                entry->bytes += packet_out->po_used_size;\n",
      "a returned line: count what a flow sends")
patch(WLB,
      "             * wipe that would otherwise rescue them). */\n",
      "             * wipe that would otherwise rescue them).\n"
      "             * Bondtun 14: once a path has been lost, pin after all, so a\n"
      "             * flow that moved here stays when the lost path returns. */\n"
      "            if (pin_flow && s->ever_lost_path) {\n"
      "                wlb_flow_insert(s, packet_out->po_flow_hash, path->path_id, now_us);\n"
      "            }\n",
      "a returned line: a flow that moved to the last line is kept there")

# 15. The Bluetooth line. It is slow (2 to 3 Mbps), so bonded like any other it
# takes a share of every download and every call and holds both up. A path the
# app adds with MQVPN_PATH_FLAG_BACKUP was a plain path under wlb and
# wlb-udp-pin; now it is an extra line for uploads: next to a line that works
# it carries only what the phone sends in the TCP lane, which fills whatever
# line has room. Calls, everything else placed packet by packet or by flow, and
# all the server sends stay off it. While no other line works it carries
# everything, both ways. Both ends see the flag (the path's STANDBY status);
# a server without this section uses the line for downloads too.
# tools/engine/bluetooth_line_test.c, and bluetooth_keepalive_test.c on a real
# connection.
patch("src/main.c",
      "            scheduler == MQVPN_SCHED_FAILOVER || scheduler == MQVPN_SCHED_BACKUP_FEC;\n"
      "        int n_backup = 0;\n"
      "        for (int i = 0; i < n_paths; i++)\n"
      "            n_backup += path_backup[i];\n",
      "            scheduler == MQVPN_SCHED_FAILOVER || scheduler == MQVPN_SCHED_BACKUP_FEC;\n"
      "        int n_backup = 0;\n"
      "        for (int i = 0; i < n_paths; i++)\n"
      "            n_backup += path_backup[i];\n"
      "        /* Bondtun 15: under wlb a marked path is the extra line */\n"
      "        if (n_backup\n"
      "            && (scheduler == MQVPN_SCHED_WLB || scheduler == MQVPN_SCHED_WLB_UDP_PIN))\n"
      "            sched_backup = 1;\n",
      "Bluetooth line: BackupPath marks one on Linux too")

patch("src/mqvpn_client.c",
      "    if (!mqvpn_sched_secondary_standby(c->config.scheduler)) return 0;\n",
      "    /* Bondtun (tools/engine-patches.sh 15): wlb's extra line for uploads */\n"
      "    if (c->config.scheduler == MQVPN_SCHED_WLB ||\n"
      "        c->config.scheduler == MQVPN_SCHED_WLB_UDP_PIN)\n"
      "        return (p->flags & MQVPN_PATH_FLAG_BACKUP) != 0;\n"
      "    if (!mqvpn_sched_secondary_standby(c->config.scheduler)) return 0;\n",
      "Bluetooth line: the flag counts under wlb")
patch(WLB,
      "static xqc_bool_t\n"
      "wlb_path_schedulable(xqc_path_ctx_t *path)\n"
      "{\n"
      "    return wlb_path_transport_ok(path) && !wlb_path_blackholed(path);\n"
      "}\n",
      "/* Bondtun (tools/engine-patches.sh 15): a STANDBY path next to one that works\n"
      " * is an extra line for the client's streams, and nothing else. */\n"
      "static xqc_bool_t\n"
      "wlb_path_uploads_only(xqc_path_ctx_t *path)\n"
      "{\n"
      "    if (path->app_path_status != XQC_APP_PATH_STATUS_STANDBY) {\n"
      "        return XQC_FALSE;\n"
      "    }\n"
      "    xqc_list_head_t *pos, *next;\n"
      "    xqc_list_for_each_safe(pos, next, &path->parent_conn->conn_paths_list) {\n"
      "        xqc_path_ctx_t *other = xqc_list_entry(pos, xqc_path_ctx_t, path_list);\n"
      "        if (other->app_path_status != XQC_APP_PATH_STATUS_STANDBY\n"
      "            && wlb_path_transport_ok(other) && !wlb_path_blackholed(other))\n"
      "        {\n"
      "            return XQC_TRUE;\n"
      "        }\n"
      "    }\n"
      "    return XQC_FALSE;\n"
      "}\n\n"
      "static xqc_bool_t\n"
      "wlb_path_schedulable(xqc_path_ctx_t *path)\n"
      "{\n"
      "    return wlb_path_transport_ok(path) && !wlb_path_blackholed(path)\n"
      "           && !wlb_path_uploads_only(path);\n"
      "}\n",
      "Bluetooth line: no calls, no flows")
patch(WLB,
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n",
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n"
      "static xqc_bool_t wlb_path_uploads_only(xqc_path_ctx_t *path); /* Bondtun 15 */\n",
      "Bluetooth line: declared before the sweep")
patch(WLB,
      "               >= WLB_PTO_EVICT_THRESH)\n"
      "        {\n"
      "            continue;\n"
      "        }\n"
      "        active_healthy_paths++;\n",
      "               >= WLB_PTO_EVICT_THRESH)\n"
      "        {\n"
      "            continue;\n"
      "        }\n"
      "        if (wlb_path_uploads_only(scan_path)) { /* Bondtun 15 */\n"
      "            continue;\n"
      "        }\n"
      "        active_healthy_paths++;\n",
      "Bluetooth line: its coming and going moves no flow")
patch(WLB,
      "        if (!reached_cwnd_check) {\n"
      "            reached_cwnd_check = XQC_TRUE;\n",
      "        /* Bondtun 15: the server's streams are downloads */\n"
      "        if (conn->conn_type == XQC_CONN_TYPE_SERVER && wlb_path_uploads_only(path)) {\n"
      "            continue;\n"
      "        }\n\n"
      "        if (!reached_cwnd_check) {\n"
      "            reached_cwnd_check = XQC_TRUE;\n",
      "Bluetooth line: no downloads")
# Stock, a STANDBY path gets no keep-alive while another works, so the
# carrier's NAT would forget it between uploads.
patch("third_party/xquic/src/transport/xqc_multipath.c",
      "        && conn->conn_settings.standby_path_probe_timeout == 0\n"
      "        && xqc_path_has_working_primary(path);\n",
      "        && conn->conn_settings.standby_path_probe_timeout == 0\n"
      "        /* Bondtun 15: by function, as a connection has its own copy of the callbacks */\n"
      "        && conn->scheduler_callback->xqc_scheduler_get_path\n"
      "           != xqc_wlb_scheduler_cb.xqc_scheduler_get_path\n"
      "        && xqc_path_has_working_primary(path);\n",
      "Bluetooth line: kept alive like the others")
patch("third_party/xquic/src/transport/xqc_multipath.c",
      '#include "src/transport/xqc_timer.h"\n',
      '#include "src/transport/xqc_timer.h"\n'
      '#include "src/transport/scheduler/xqc_scheduler_wlb.h"\n',
      "Bluetooth line: which scheduler runs")
# The engine's own test said that the flag does nothing under wlb.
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
      "/* Bondtun (tools/engine-patches.sh 15): the extra line for uploads */\n"
      "TEST(backup_flag_marks_the_extra_line_with_wlb)\n"
      "{\n"
      "    const mqvpn_scheduler_t wlb[] = {MQVPN_SCHED_WLB, MQVPN_SCHED_WLB_UDP_PIN};\n"
      "    for (int i = 0; i < 2; i++) {\n"
      "        mqvpn_client_t *c = make_sched_test_client(wlb[i]);\n"
      "        mqvpn_path_handle_t h0 = add_flagged_path(c, \"eth0\", 0);\n"
      "        mqvpn_path_handle_t h1 = add_flagged_path(c, \"wwan0\", MQVPN_PATH_FLAG_BACKUP);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h0, 1), 0);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h1, 0), 1);\n"
      "        /* the other way round: the tunnel started on Bluetooth */\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h1, 1), 1);\n"
      "        ASSERT_EQ(mqvpn_client_test_path_is_backup(c, h0, 0), 0);\n"
      "        mqvpn_client_destroy(c);\n"
      "    }\n"
      "}\n",
      "Bluetooth line: the engine's test of the flag")
patch("tests/test_api.c",
      "    run_backup_flag_has_no_effect_with_wlb();\n",
      "    run_backup_flag_marks_the_extra_line_with_wlb();\n",
      "Bluetooth line: and it runs")

# 17. A call's home line. Stock, a call's packets are placed like any other
# flow's: its audio shares a line with whatever upload or download is on it,
# waits in the same queues, and moves when that line loses 2% of its packets.
# Now a call (SIP signalling on UDP 5060/5061, and RTP-shaped audio on any
# port) has one line, the phone's own cellular unless [Lines] call-line says
# otherwise. It stays there until that line dies (or, for 2 s, loses 15% or
# takes 800 ms: too bad for any call), then moves once and stays.
# Its packets go out ahead of queued data, and while audio runs all other
# traffic uses the other lines, if they can carry it; afterwards it goes back.
# The server does the same with what it sends to the phone, on the line the
# phone's audio arrives on (tools/engine/call_line.c, call_kind.c). Every
# congestion number stays as it is; tools/engine/call_line_test.c.
patch(WLB,
      "/** Top-level scheduler state, allocated by xquic via xqc_wlb_scheduler_size(). */\n",
      "/* Bondtun (tools/engine-patches.sh 17): the call's home line. */\n"
      "typedef struct {\n"
      "    uint64_t    path;\n"
      "    uint32_t    sent, lost; /* datagrams */\n"
      "} wlb_bt_count_t;\n"
      "typedef struct {\n"
      "    uint64_t    home;\n"
      "    xqc_bool_t  has_home;\n"
      "    uint32_t    audio_n;    /* audio packets in a row, up to the count that makes a call */\n"
      "    uint64_t    audio_us;   /* the last one */\n"
      "    uint64_t    heard_us;   /* server: the last one from the phone on home */\n"
      "    /* phone: how home and the best other line did since the last look */\n"
      "    wlb_bt_count_t home_n, other_n;\n"
      "    uint64_t    look_us;\n"
      "    uint32_t    bad_n;      /* looks in a row home was too bad for a call */\n"
      "    uint64_t    left;       /* phone: the line a call left for that, and when */\n"
      "    uint64_t    left_us;\n"
      "    uint64_t    kept_free;  /* the line the last sweep found reserved */\n"
      "    /* can the other lines carry the data while the call runs? */\n"
      "    xqc_bool_t  judged, share;\n"
      "    uint64_t    judged_home, judged_us, judged_delivered;\n"
      "    uint64_t    need_Bps;\n"
      "    uint32_t    weak_n;     /* looks in a row they couldn't */\n"
      "} wlb_bt_call_t;\n"
      "\n"
      "/** Top-level scheduler state, allocated by xquic via xqc_wlb_scheduler_size(). */\n",
      "a call's line: state")
patch(WLB,
      "    xqc_bool_t           ever_lost_path;\n"
      "    xqc_log_t           *log;\n",
      "    xqc_bool_t           ever_lost_path;\n"
      "    wlb_bt_call_t        bt_call;\n"
      "    xqc_log_t           *log;\n",
      "a call's line: kept with the scheduler")
patch(WLB,
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n",
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n"
      "static uint64_t bt_call_reserved(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t now_us);\n",
      "a call's line: declared")
patch(WLB,
      "    s->recovery_prefer_path_id = WLB_NO_PATH_ID;\n"
      "}\n",
      "    s->recovery_prefer_path_id = WLB_NO_PATH_ID;\n"
      "    s->bt_call.kept_free = WLB_NO_PATH_ID;\n"
      "}\n",
      "a call's line: none at the start")
patch(WLB,
      "    if (path_count_increased) {\n"
      "        /* Always refresh",
      "    /* Bondtun 17: the call's line is free again (the call ended or moved):\n"
      "     * to everything else, that is a line that came back. */\n"
      "    uint64_t bt_free = bt_call_reserved(s, conn, now_us);\n"
      "    if (s->bt_call.kept_free != WLB_NO_PATH_ID && s->bt_call.kept_free != bt_free\n"
      "        && !has_new_path && wlb_find_path_ctx(conn, s->bt_call.kept_free) != NULL)\n"
      "    {\n"
      "        has_new_path = XQC_TRUE;\n"
      "        newly_seen_path_id = s->bt_call.kept_free;\n"
      "    }\n"
      "    s->bt_call.kept_free = bt_free;\n"
      "\n"
      "    if (path_count_increased) {\n"
      "        /* Always refresh",
      "a call's line: data returns to it after the call")
patch(WLB,
      "wlb_pick_pin_path(xqc_wlb_scheduler_t *s, xqc_connection_t *conn)\n{\n",
      "wlb_pick_pin_path(xqc_wlb_scheduler_t *s, xqc_connection_t *conn)\n{\n"
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n",
      "a call's line: pins, look")
patch(WLB,
      "        if (path == NULL) {\n            continue;\n        }\n"
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "        if (path == NULL || path->path_id == bt_free) {\n            continue;\n        }\n"
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "a call's line: no flow is placed on it")
patch(WLB,
      "                xqc_packet_out_t *packet_out, int check_cwnd)\n{\n"
      "    int best = -1;\n",
      "                xqc_packet_out_t *packet_out, int check_cwnd)\n{\n"
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n"
      "    int best = -1;\n",
      "a call's line: datagrams, look")
patch(WLB,
      "        if (path == NULL) {\n            continue;\n        }\n"
      "        if (check_cwnd && !xqc_scheduler_check_path_can_send",
      "        if (path == NULL || path->path_id == bt_free) {\n            continue;\n        }\n"
      "        if (check_cwnd && !xqc_scheduler_check_path_can_send",
      "a call's line: no datagram spills onto it")
patch(WLB,
      "    xqc_bool_t reached_cwnd_check = XQC_FALSE;\n",
      "    xqc_bool_t reached_cwnd_check = XQC_FALSE;\n"
      "    /* Bondtun 17: data keeps off the call's line; acks and control may use it. */\n"
      "    uint64_t bt_free = (packet_out->po_frame_types & (XQC_FRAME_BIT_STREAM | XQC_FRAME_BIT_DATAGRAM))\n"
      "        ? bt_call_reserved(conn->scheduler, conn, xqc_monotonic_timestamp()) : WLB_NO_PATH_ID;\n",
      "a call's line: streams, look")
patch(WLB,
      "            || (path->path_flag & XQC_PATH_FLAG_SOCKET_ERROR)\n"
      "            || (reinject && (packet_out->po_path_id == path->path_id)))\n",
      "            || (path->path_flag & XQC_PATH_FLAG_SOCKET_ERROR)\n"
      "            || path->path_id == bt_free\n"
      "            || (reinject && (packet_out->po_path_id == path->path_id)))\n",
      "a call's line: no stream data on it")
patch(WLB,
      "                entry->displaced = XQC_TRUE; /* placed again below (Bondtun 14) */\n"
      "            }\n",
      "                entry->displaced = XQC_TRUE; /* placed again below (Bondtun 14) */\n"
      "            }\n"
      "            /* Bondtun 17: its line is kept for a call; placed on another below,\n"
      "             * and again when the call is over. */\n"
      "            if (path && path->path_id == bt_call_reserved(s, conn, now_us)) {\n"
      "                entry->displaced = XQC_TRUE;\n"
      "                path = NULL;\n"
      "            }\n",
      "a call's line: running flows leave it")
append(WLB, "\n" + open(f"{TOOLS}/engine/call_line.c").read(), "a call's line: the rules")
patch(f"{XQ}/transport/xqc_conn.h",
      "    void                           *bt_cc_knobs;\n",
      "    void                           *bt_cc_knobs;\n"
      "    /* Bondtun 17: the line the datagram being delivered came on, and set\n"
      "     * while a call's datagram is being sent */\n"
      "    uint64_t                        bt_dgram_rx_path;\n"
      "    xqc_bool_t                      bt_call_send;\n"
      "    xqc_bool_t                      bt_call_off; /* the phone's call-line is off */\n",
      "a call's line: on the connection")
patch(f"{XQ}/transport/xqc_frame.c",
      "        conn->app_proto_cbs.dgram_cbs.datagram_read_notify(\n",
      "        conn->bt_dgram_rx_path = packet_in->pi_path_id; /* Bondtun 17 */\n"
      "        conn->app_proto_cbs.dgram_cbs.datagram_read_notify(\n",
      "a call's line: where the phone's audio came in")
# A call's packet doesn't wait for the data queued before it: it is not held
# up by a full backlog or a full send buffer (an upload on the TCP lane keeps
# it full), and goes in the list xquic sends first (its acks and
# path control), which congestion control doesn't hold back. About 100 kbit/s.
patch(f"{XQ}/transport/xqc_datagram.c",
      "        conn->conn_flag |= XQC_CONN_FLAG_DGRAM_WAIT_FOR_1RTT;\n"
      "        return -XQC_EAGAIN;\n"
      "    }\n"
      "\n"
      "    if (xqc_datagram_backlog_full(conn)) {\n"
      "        return -XQC_EAGAIN;\n"
      "    }\n"
      "\n"
      "    if (!xqc_send_queue_can_write(conn->conn_send_queue)) {\n",
      "        conn->conn_flag |= XQC_CONN_FLAG_DGRAM_WAIT_FOR_1RTT;\n"
      "        return -XQC_EAGAIN;\n"
      "    }\n"
      "\n"
      "    if (!conn->bt_call_send && xqc_datagram_backlog_full(conn)) { /* Bondtun 17 */\n"
      "        return -XQC_EAGAIN;\n"
      "    }\n"
      "\n"
      "    if (!conn->bt_call_send && !xqc_send_queue_can_write(conn->conn_send_queue)) {\n",
      "a call's line: not held up by a full backlog")
patch(f"{XQ}/transport/xqc_packet_out.c",
      "    packet_out->po_flag |= XQC_POF_DGRAM_UNSENT;\n"
      "    conn->conn_send_queue->sndq_dgram_unsent++;\n",
      "    packet_out->po_flag |= XQC_POF_DGRAM_UNSENT;\n"
      "    conn->conn_send_queue->sndq_dgram_unsent++;\n"
      "    if (conn->bt_call_send) { /* Bondtun 17: a call's packet goes first */\n"
      "        xqc_send_queue_move_to_high_pri(&packet_out->po_list, conn->conn_send_queue);\n"
      "    }\n",
      "a call's line: its packets go first")
append(f"{XQ}/transport/xqc_datagram.c",
       "\n/* Bondtun (tools/engine-patches.sh 17): a call's datagram, on its line and\n"
       " * ahead of the data. */\n"
       "void\n"
       "xqc_bondtun_call_sending(xqc_connection_t *conn, int on)\n"
       "{\n"
       "    conn->bt_call_send = on ? XQC_TRUE : XQC_FALSE;\n"
       "}\n",
       "a call's line: marked while it is sent")
patch("third_party/xquic/scripts/xquic.lds",
      "        xqc_bondtun_bbr2_set;\n",
      "        xqc_bondtun_bbr2_set;\n"
      "        xqc_bondtun_call_path;\n"
      "        xqc_bondtun_call_heard;\n"
      "        xqc_bondtun_call_off;\n"
      "        xqc_bondtun_call_sending;\n",
      "a call's line: exported")

# The setting: 0 the line with the least delay, 1 the phone's own cellular,
# 2 its own Wi-Fi, 3 a borrowed one. Falls back to the least delay. 4: off, the
# phone's calls go like any other packet, and a bondtun-call header asks the
# server for the same. A backup path (Bluetooth, section 15) is never picked.
patch("src/mqvpn_conn_settings.c",
      "uint32_t mqvpn_bondtun_dead_after_ms = 0;\n",
      "uint32_t mqvpn_bondtun_dead_after_ms = 0;\n"
      "int mqvpn_bondtun_call_line = 1;\n"
      "void mqvpn_bondtun_set_call_line(int line);\n"
      "\n"
      "void\n"
      "mqvpn_bondtun_set_call_line(int line)\n"
      "{\n"
      "    mqvpn_bondtun_call_line = line >= 0 && line <= 4 ? line : 1;\n"
      "}\n",
      "a call's line: setting")
CALL_API = (
      "/* Bondtun (tools/engine-patches.sh 17): a call's home line. */\n"
      + open(f"{TOOLS}/engine/call_kind.c").read() +
      "\nuint64_t xqc_bondtun_call_path(xqc_connection_t *conn, int audio, uint64_t prefer);\n"
      "void xqc_bondtun_call_heard(xqc_connection_t *conn, int audio);\n"
      "void xqc_bondtun_call_sending(xqc_connection_t *conn, int on);\n"
      "\n"
      "/* Sends a call's framed packet on its line. Below 0: it couldn't go, send\n"
      " * it like any other packet. */\n"
      "static xqc_int_t\n"
      "bt_call_send(xqc_h3_conn_t *h3, uint64_t path_id, const uint8_t *buf, size_t n,\n"
      "             uint64_t *dgram_id, xqc_data_qos_level_t qos)\n"
      "{\n"
      "    xqc_connection_t *xc = xqc_h3_conn_get_xqc_conn(h3);\n"
      "    xqc_bondtun_call_sending(xc, 1);\n"
      "    xqc_int_t r = xqc_h3_ext_datagram_send_on_path(h3, (void *)buf, n, dgram_id, qos, path_id);\n"
      "    xqc_bondtun_call_sending(xc, 0);\n"
      "    return r;\n"
      "}\n"
      "\n")
patch(CLI,
      "/* MASQUE framing + flow-hash hint + datagram send + reorder commit +\n",
      CALL_API +
      "extern int mqvpn_bondtun_call_line; /* mqvpn_conn_settings.c */\n"
      "\n"
      "/* What the app calls a line: pdp_ip0 or cellular-1 is the phone's own\n"
      " * cellular, en0 or wifi-1 its own Wi-Fi, any other a borrowed one. */\n"
      "static int\n"
      "bt_call_line_kind(const char *name)\n"
      "{\n"
      "    if (strncmp(name, \"pdp_ip\", 6) == 0 || strncmp(name, \"cellular-\", 9) == 0) return 1;\n"
      "    if (strncmp(name, \"wifi-\", 5) == 0) return 2;\n"
      "    if (name[0] == 'e' && name[1] == 'n' && name[2] >= '0' && name[2] <= '9' &&\n"
      "        !strchr(name, ' '))\n"
      "        return 2;\n"
      "    return 3;\n"
      "}\n"
      "\n"
      "/* The line this packet of a call goes on, or UINT64_MAX: not a call's. */\n"
      "static uint64_t\n"
      "bt_call_line_for(mqvpn_client_t *c, cli_conn_t *conn, const uint8_t *pkt, size_t len)\n"
      "{\n"
      "    int kind = conn->test_send ? BT_CALL_NONE : bt_call_kind(pkt, len);\n"
      "    if (kind == BT_CALL_NONE || mqvpn_bondtun_call_line == 4) return UINT64_MAX;\n"
      "    uint64_t prefer = UINT64_MAX;\n"
      "    for (int i = 0; mqvpn_bondtun_call_line && i < c->n_paths; i++) {\n"
      "        const path_entry_t *p = &c->paths[i];\n"
      "        if (p->xquic_path_live && p->state == PATH_LC_ACTIVE &&\n"
      "            !(p->flags & MQVPN_PATH_FLAG_BACKUP) &&\n"
      "            bt_call_line_kind(p->name) == mqvpn_bondtun_call_line) {\n"
      "            prefer = p->xqc_path_id;\n"
      "            break;\n"
      "        }\n"
      "    }\n"
      "    return xqc_bondtun_call_path(xqc_h3_conn_get_xqc_conn(conn->h3_conn),\n"
      "                                 kind == BT_CALL_AUDIO, prefer);\n"
      "}\n"
      "\n"
      "/* MASQUE framing + flow-hash hint + datagram send + reorder commit +\n",
      "a call's line: the phone picks it")
patch(CLI,
      "    /* behind packets already queued, a redundant copy would overtake them */\n",
      "    uint64_t call_line = bt_call_line_for(c, conn, pkt, len); /* Bondtun 17 */\n"
      "    /* behind packets already queued, a redundant copy would overtake them */\n",
      "a call's line: every packet of a call counts")
patch(CLI,
      "    if (conn->dgram_fq && !mqvpn_dgram_fq_empty(conn->dgram_fq)) {\n"
      "        xret = -XQC_EAGAIN; /* wait behind the packets already queued */\n",
      "    if (call_line != UINT64_MAX &&\n"
      "        bt_call_send(conn->h3_conn, call_line, frame_buf, frame_written, &dgram_id,\n"
      "                     mqvpn_dgram_qos_level(c->config.scheduler)) >= 0) {\n"
      "        xret = XQC_OK; /* Bondtun 17: gone, on the call's line */\n"
      "    } else if (conn->dgram_fq && !mqvpn_dgram_fq_empty(conn->dgram_fq)) {\n"
      "        xret = -XQC_EAGAIN; /* wait behind the packets already queued */\n",
      "a call's line: the phone sends on it")

patch(CLI,
      "    xqc_http_header_t hdrs[10] = {\n",
      "    extern int mqvpn_bondtun_call_line; /* mqvpn_conn_settings.c */\n"
      "    xqc_http_header_t hdrs[11] = {\n",
      "a call's line: room for the header")
patch(CLI,
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 10};\n",
      "    if (mqvpn_bondtun_call_line == 4) { /* Bondtun 17: off, on the server too */\n"
      "        hdrs[hdr_count].name = (struct iovec){.iov_base = \"bondtun-call\", .iov_len = 12};\n"
      "        hdrs[hdr_count].value = (struct iovec){.iov_base = \"off\", .iov_len = 3};\n"
      "        hdrs[hdr_count].flags = 0;\n"
      "        hdr_count++;\n"
      "    }\n"
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 11};\n",
      "a call's line: off, told to the server")

SRV = "src/mqvpn_server.c"
patch(SVRI,
      "    size_t bt_cc_len;\n",
      "    size_t bt_cc_len;\n"
      "    int bt_call_off; /* Bondtun 17: the phone's call-line is off */\n",
      "a call's line: the request's header")
patch(SRV,
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n",
      "        if (h->name.iov_len == 12 && memcmp(h->name.iov_base, \"bondtun-call\", 12) == 0)\n"
      "            out->bt_call_off = h->value.iov_len == 3 && memcmp(h->value.iov_base, \"off\", 3) == 0;\n"
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n",
      "a call's line: the server reads the header")
patch(SRV,
      "    /* Bondtun 13: the phone's own BBR numbers, for its connection only */\n",
      "    if (req_hdrs->bt_call_off) { /* Bondtun 17 */\n"
      "        xqc_bondtun_call_off(xqc_h3_conn_get_xqc_conn(conn->h3_conn));\n"
      "        LOG_I(s, \"calls go like any other packet (user=%s)\", conn->username);\n"
      "    }\n"
      "    /* Bondtun 13: the phone's own BBR numbers, for its connection only */\n",
      "a call's line: the server leaves it alone")
patch(SRV,
      "/* Bondtun 13 (xquic, tools/engine/cc_conn.c). */\n",
      "void xqc_bondtun_call_off(xqc_connection_t *conn); /* Bondtun 17 (call_line.c) */\n"
      "/* Bondtun 13 (xquic, tools/engine/cc_conn.c). */\n",
      "a call's line: the server's declaration")
patch(SRV,
      "/*\n * forward_inner_ip — post-process one de-stamped inner IP packet received from a\n",
      CALL_API +
      "/*\n * forward_inner_ip — post-process one de-stamped inner IP packet received from a\n",
      "a call's line: on the server")
patch(SRV,
      "    /* The TTL / hop limit is decremented in a copy: pkt is xquic's buffer. */\n",
      "    int call_kind = bt_call_kind(pkt, len); /* Bondtun 17 */\n"
      "    if (call_kind != BT_CALL_NONE)\n"
      "        xqc_bondtun_call_heard(xqc_h3_conn_get_xqc_conn(conn->h3_conn),\n"
      "                               call_kind == BT_CALL_AUDIO);\n"
      "\n"
      "    /* The TTL / hop limit is decremented in a copy: pkt is xquic's buffer. */\n",
      "a call's line: the server hears it")
patch(SRV,
      "    if (target->dgram_fq && !mqvpn_dgram_fq_empty(target->dgram_fq)) {\n"
      "        xret = -XQC_EAGAIN; /* wait behind the packets already queued */\n",
      "    /* Bondtun 17: a call's packet goes on the call's line */\n"
      "    int call_kind = bt_call_kind(pkt, len);\n"
      "    uint64_t call_line = call_kind == BT_CALL_NONE\n"
      "        ? UINT64_MAX\n"
      "        : xqc_bondtun_call_path(xqc_h3_conn_get_xqc_conn(target->h3_conn),\n"
      "                                call_kind == BT_CALL_AUDIO, UINT64_MAX);\n"
      "    if (call_line != UINT64_MAX &&\n"
      "        bt_call_send(target->h3_conn, call_line, frame_buf, frame_written, &dgram_id,\n"
      "                     mqvpn_dgram_qos_level(target->eff_sched)) >= 0) {\n"
      "        xret = XQC_OK;\n"
      "    } else if (target->dgram_fq && !mqvpn_dgram_fq_empty(target->dgram_fq)) {\n"
      "        xret = -XQC_EAGAIN; /* wait behind the packets already queued */\n",
      "a call's line: the server sends on it")

# 19. A download's confirmations no longer fill a weak uplink. Stock, a phone
# sends one for about every second packet it gets, twice over: the engine's
# own, and with one line (where TCP skips the lane under tcp-lane-mode auto)
# each app connection's TCP ACK as a full tunnel packet. 60 Mbit/s down is
# then over 2 Mbit/s of confirmations. A modem can thin plain TCP's; it can't see
# inside the tunnel. On a 0.7 Mbit/s uplink that held a 176 Mbit/s download to 8.
# Each confirmation covers everything before it, so now, on phones only, both
# kinds go out about four times a round trip: the engine's every 20 ms or
# sooner (it promises the server 25), an app's (tools/engine/ack_thin.c) every
# 50 ms or sooner. Ones that report a loss or carry data are not held, and
# the TCP lane's (QUIC streams) stay as they were: thinned, simulated lane
# downloads lost 15 to 35%. Profile: thin-confirmations.
patch("third_party/xquic/src/transport/xqc_send_ctl.h",
      "    uint64_t                    ctl_ack_sent_cnt;\n",
      "    uint64_t                    ctl_ack_sent_cnt;\n"
      "    /* Bondtun 19: when the last ACK went out; the last packet had stream data */\n"
      "    xqc_usec_t                  ctl_bt_ack_at;\n"
      "    uint8_t                     ctl_bt_got_stream;\n",
      "fewer confirmations: when each line last sent one")
patch("third_party/xquic/src/transport/xqc_send_ctl.c",
      "    send_ctl->ctl_ack_sent_cnt = 0;\n",
      "    send_ctl->ctl_ack_sent_cnt = 0;\n    send_ctl->ctl_bt_ack_at = 0;\n"
      "    send_ctl->ctl_bt_got_stream = 0;\n",
      "fewer confirmations: a new line has sent none")
ACKS = f"{E}/third_party/xquic/src/transport/xqc_packet_out.c"
sent = "    path->path_send_ctl->ctl_ack_sent_cnt++;\n"
s = open(ACKS).read()
if s.count(sent) != 3:
    print("::error::engine-patches: fewer confirmations: the three places an ACK is written moved")
    sys.exit(1)
open(ACKS, "w").write(s.replace(sent, sent +
      "    path->path_send_ctl->ctl_bt_ack_at = xqc_monotonic_timestamp();\n"))
print("engine-patches: fewer confirmations: each one is timed")
append("third_party/xquic/src/transport/xqc_recv_record.c",
       "\n/* Bondtun 19: the profile's thin-confirmations. */\n"
       "static int xqc_bt_thin_acks = 1;\n\n"
       "void\nxqc_bondtun_set_thin_acks(int on)\n{\n    xqc_bt_thin_acks = on != 0;\n}\n\n"
       "int\nxqc_bondtun_thin_acks(void)\n{\n    return xqc_bt_thin_acks;\n}\n",
       "fewer confirmations: the switch")
patch("third_party/xquic/src/transport/xqc_recv_record.h",
      "void xqc_maybe_should_ack(",
      "void xqc_bondtun_set_thin_acks(int on);\n"
      "int xqc_bondtun_thin_acks(void);\n\n"
      "void xqc_maybe_should_ack(",
      "fewer confirmations: where it is asked")
patch("third_party/xquic/scripts/xquic.lds",
      "        xqc_bondtun_bbr2_set;\n",
      "        xqc_bondtun_bbr2_set;\n"
      "        xqc_bondtun_set_thin_acks;\n"
      "        xqc_bondtun_thin_acks;\n",
      "fewer confirmations: exported")
patch("third_party/xquic/src/transport/xqc_recv_record.c",
      "    uint32_t ack_frequency = xqc_get_ack_frequency(conn, path);\n",
      "    uint32_t ack_frequency = xqc_get_ack_frequency(conn, path);\n"
      "\n"
      "    /* Bondtun (tools/engine-patches.sh 19): a phone confirms DATAGRAMs about four\n"
      "     * times a round trip, not every second one; the ACK timer sends the rest. */\n"
      "    if (pns == XQC_PNS_APP_DATA && conn->conn_type == XQC_CONN_TYPE_CLIENT && !out_of_order\n"
      "        && xqc_bondtun_thin_acks()\n"
      "        && !send_ctl->ctl_bt_got_stream\n"
      "        && send_ctl->ctl_ack_eliciting_pkt[pns] >= ack_frequency)\n"
      "    {\n"
      "        xqc_usec_t due = send_ctl->ctl_bt_ack_at + xqc_min(send_ctl->ctl_srtt / 4, 20 * 1000);\n"
      "        if (now < due) {\n"
      "            xqc_timer_t *t =\n"
      "                &send_ctl->path_timer_manager.timer[XQC_TIMER_ACK_INIT + pns];\n"
      "            if (!t->timer_is_set || t->expire_time > due) {\n"
      "                xqc_timer_set(&send_ctl->path_timer_manager, XQC_TIMER_ACK_INIT + pns, now,\n"
      "                              due - now);\n"
      "            }\n"
      "            return;\n"
      "        }\n"
      "    }\n",
      "fewer confirmations: the engine's own")
patch("third_party/xquic/src/transport/xqc_conn.c",
      "        xqc_maybe_should_ack(c, path, pn_ctl, pns, out_of_order,\n",
      "        send_ctl->ctl_bt_got_stream = /* Bondtun 19 */\n"
      "            (packet_in->pi_frame_types & XQC_FRAME_BIT_STREAM) != 0;\n"
      "        xqc_maybe_should_ack(c, path, pn_ctl, pns, out_of_order,\n",
      "fewer confirmations: not the TCP lane's")
patch("src/mqvpn_client.c",
      "static int\ncli_on_tun_packet_one(mqvpn_client_t *c,",
      open(f"{TOOLS}/engine/ack_thin.c").read() +
      "\nint xqc_bondtun_thin_acks(void);\n"
      "\n/* One tunnel per app, so one table. */\n"
      "static bt_ack_thin_t bt_acks;\n"
      "\n"
      "static void\n"
      "bt_acks_send(void *ctx, const uint8_t *pkt, size_t len)\n"
      "{\n"
      "    mqvpn_client_t *c = ctx;\n"
      "    if (c->conn && c->conn->tunnel_ok) tun_send_datagram(c, c->conn, pkt, len, 0, NULL, 0);\n"
      "}\n"
      "\n"
      "/* A quarter of the quickest live line's round trip, at most 50 ms; looked up\n"
      " * every 50 ms. */\n"
      "static uint64_t\n"
      "bt_acks_gap(mqvpn_client_t *c, uint64_t now)\n"
      "{\n"
      "    static uint64_t looked_at, gap;\n"
      "    if (now - looked_at < 50000) return gap;\n"
      "    looked_at = now;\n"
      "    uint64_t rtt = 0;\n"
      "    xqc_conn_stats_t st = xqc_conn_get_stats(c->engine, &c->conn->cid);\n"
      "    for (int i = 0; i < c->n_paths; i++) {\n"
      "        const path_entry_t *p = &c->paths[i];\n"
      "        if (!p->xquic_path_live || p->state != PATH_LC_ACTIVE) continue;\n"
      "        const xqc_path_metrics_t *m = xqc_find_path_metrics(&st, p->xqc_path_id);\n"
      "        if (m && m->path_srtt && (!rtt || m->path_srtt < rtt)) rtt = m->path_srtt;\n"
      "    }\n"
      "    free(st.paths_info);\n"
      "    gap = rtt / 4 < 50000 ? rtt / 4 : 50000;\n"
      "    return gap;\n"
      "}\n"
      "\n"
      "static int\ncli_on_tun_packet_one(mqvpn_client_t *c,",
      "fewer confirmations: the apps' TCP ones")
patch("src/mqvpn_client.c",
      "    return tun_send_datagram(c, conn, pkt, len, do_stamp, &peek, redundant);\n}\n\ntypedef",
      "    if (!do_stamp && !redundant && c->engine && xqc_bondtun_thin_acks()) { /* Bondtun 19 */\n"
      "        uint64_t now = client_now_us(c);\n"
      "        if (bt_ack_offer(&bt_acks, pkt, len, now, bt_acks_gap(c, now), bt_acks_send, c))\n"
      "            return MQVPN_OK;\n"
      "    }\n"
      "    return tun_send_datagram(c, conn, pkt, len, do_stamp, &peek, redundant);\n}\n\ntypedef",
      "fewer confirmations: held as they leave the phone's apps")
patch("src/mqvpn_client.c",
      "    if (c->conn) cli_fq_drain(c, c->conn);\n    if (c->engine)",
      "    if (c->conn) cli_fq_drain(c, c->conn);\n"
      "    bt_ack_tick(&bt_acks, client_now_us(c), bt_acks_send, c); /* Bondtun 19 */\n"
      "    if (c->engine)",
      "fewer confirmations: a held one goes out on time")
patch("src/mqvpn_client.c",
      "    out->next_timer_ms = ms > 0 ? ms : 1;\n",
      "    {   /* Bondtun 19: shorten-only, as above */\n"
      "        uint64_t due = bt_ack_next(&bt_acks), t = client_now_us(c);\n"
      "        if (due != UINT64_MAX) {\n"
      "            int ams = due > t ? (int)((due - t) / 1000) + 1 : 1;\n"
      "            if (ms > 0 && ams < ms) ms = ams;\n"
      "        }\n"
      "    }\n"
      "\n"
      "    out->next_timer_ms = ms > 0 ? ms : 1;\n",
      "fewer confirmations: the phone wakes for it")

# 20. The backup server (profile: backup-location, auto-switch). Stock, a client
# belongs to one server for life. mqvpn_bondtun_switch_server gives a client
# that isn't connected (still starting, or reconnecting) another server: its
# address, name, key and pin. It drops the attempt under way and tries the new
# one at once, on the same lines. Refused (-1) while a tunnel is up or coming
# up, so a server that answered at the last moment keeps the phone. A
# certificate the old server got refused for doesn't end the client then: the
# new one shows its own.
patch("src/mqvpn_client.c",
      "    uint64_t reconnect_scheduled_us;\n    int shutting_down;\n",
      "    uint64_t reconnect_scheduled_us;\n"
      "    int bondtun_go_now; /* engine-patches.sh 20: server switched, start at once */\n"
      "    int shutting_down;\n",
      "backup server: switched flag")
patch("src/mqvpn_client.c",
      "    if (!c->shutting_down && c->config.reconnect_enable && !cert_rejected) {\n"
      "        int delay = client_arm_reconnect_timer(c);\n",
      "    if (!c->shutting_down && c->config.reconnect_enable && (!cert_rejected || c->bondtun_go_now)) {\n"
      "        int delay = client_arm_reconnect_timer(c);\n"
      "        if (c->bondtun_go_now) { /* Bondtun 20 */\n"
      "            c->bondtun_go_now = 0;\n"
      "            c->reconnect_attempts = 0;\n"
      "            c->reconnect_scheduled_us = client_now_us(c);\n"
      "            delay = 0;\n"
      "        }\n",
      "backup server: no wait after a switch")
patch("src/mqvpn_client.c",
      "/* ── Redundant-mode test hooks (declared in mqvpn_internal.h) ── */\n",
      "/* Bondtun (engine-patches.sh 20): another server for a client that isn't\n"
      " * connected. sni \"\": the host's name; pin \"\": none. 0: switched; -1: not\n"
      " * now, or not a usable server (nothing changed). Tick thread, never from a\n"
      " * callback. */\n"
      "int mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni,\n"
      "                                const char *key, int insecure, const char *pin,\n"
      "                                const struct sockaddr *addr, socklen_t addrlen);\n"
      "\n"
      "int\n"
      "mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni,\n"
      "                            const char *key, int insecure, const char *pin,\n"
      "                            const struct sockaddr *addr, socklen_t addrlen)\n"
      "{\n"
      "    if (!c || !host || !host[0] || !sni || !key || !pin || !addr || port < 1 || port > 65535) return -1;\n"
      "    ASSERT_TICK_THREAD(c);\n"
      "    if (c->shutting_down || c->in_connect || !c->config.reconnect_enable || (insecure && pin[0])) return -1;\n"
      "    if (c->state != MQVPN_STATE_CONNECTING && c->state != MQVPN_STATE_AUTHENTICATING &&\n"
      "        c->state != MQVPN_STATE_RECONNECTING)\n"
      "        return -1;\n"
      "    if (c->conn && c->conn->tunnel_ok) return -1;\n"
      "    /* the pin first: the only setter here that can refuse */\n"
      "    if (mqvpn_config_set_server_pin(&c->config, pin) != MQVPN_OK) return -1;\n"
      "    if (mqvpn_client_set_server_addr(c, addr, addrlen) != MQVPN_OK) return -1;\n"
      "    mqvpn_config_set_server(&c->config, host, port);\n"
      "    mqvpn_config_set_tls_server_name(&c->config, sni);\n"
      "    mqvpn_config_set_auth_key(&c->config, key);\n"
      "    mqvpn_config_set_insecure(&c->config, insecure);\n"
      "    c->reconnect_attempts = 0;\n"
      "    LOG_I(c, \"switching to another server\");\n"
      "    if (c->conn) {\n"
      "        /* its end is no news to the app: it asked for it */\n"
      "        c->conn->tunnel_notified = 1;\n"
      "        c->bondtun_go_now = 1;\n"
      "        c->handshake_started_us = 0;\n"
      "        xqc_h3_conn_close(c->engine, &c->conn->cid);\n"
      "    } else {\n"
      "        c->reconnect_scheduled_us = client_now_us(c);\n"
      "    }\n"
      "    return 0;\n"
      "}\n"
      "\n"
      "/* ── Redundant-mode test hooks (declared in mqvpn_internal.h) ── */\n",
      "backup server: switch")

# 21. Line priority. The phone's Links screen says which lines are used first
# and which last, and both ends follow it under wlb: data goes on the first
# lines while they have room, and what doesn't fit on the next ones
# (tools/engine/line_priority.c). The phone tells the server in a
# capsule on the tunnel's own stream; a server without this section skips it,
# as RFC 9297 asks, and only the uploads follow. Backup lines (section 15) and
# a call's line (17) stay as they are, and with every line on normal nothing is
# sent and nothing changes. tools/engine/line_priority_test.c.
patch("third_party/xquic/src/transport/xqc_conn.h",
      "    xqc_bool_t                      bt_call_off; /* the phone's call-line is off */\n",
      "    xqc_bool_t                      bt_call_off; /* the phone's call-line is off */\n"
      "    /* Bondtun 21: the lines whose priority isn't normal: -1 last, 1 first */\n"
      "#define XQC_BT_PRIO_MAX 16\n"
      "    uint32_t                        bt_prio_n;\n"
      "    uint64_t                        bt_prio_path[XQC_BT_PRIO_MAX];\n"
      "    int8_t                          bt_prio_level[XQC_BT_PRIO_MAX];\n",
      "line priority: kept with the connection")
patch(WLB,
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n",
      "static xqc_path_ctx_t *wlb_find_path_ctx(xqc_connection_t *conn, uint64_t path_id);\n"
      "#define BT_PRIO_ANY (-3) /* Bondtun 21: below every rank */\n"
      "static int bt_prio_rank(xqc_connection_t *conn, xqc_path_ctx_t *path);\n"
      "static int bt_prio_top(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t bt_free,\n"
      "                       xqc_packet_out_t *packet_out, int check_cwnd);\n",
      "line priority: declared")
patch(WLB,
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n"
      "    int best = -1;\n",
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n"
      "    int top = bt_prio_top(s, conn, bt_free, packet_out, check_cwnd); /* Bondtun 21 */\n"
      "    int best = -1;\n",
      "line priority: datagrams, look")
patch(WLB,
      "        if (check_cwnd && !xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].deficit +=",
      "        if (check_cwnd && !xqc_scheduler_check_path_can_send(path, packet_out, check_cwnd)) {\n"
      "            continue;\n"
      "        }\n"
      "        if (bt_prio_rank(conn, path) < top) { /* Bondtun 21 */\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].deficit +=",
      "line priority: datagrams")
patch(WLB,
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "        if (bt_prio_rank(conn, path) < bt_top) { /* Bondtun 21 */\n"
      "            continue;\n"
      "        }\n"
      "        s->paths[i].pin_deficit += (int64_t)s->paths[i].weight;\n",
      "line priority: new flows")
patch(WLB,
      "wlb_pick_pin_path(xqc_wlb_scheduler_t *s, xqc_connection_t *conn)\n{\n"
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n",
      "wlb_pick_pin_path(xqc_wlb_scheduler_t *s, xqc_connection_t *conn)\n{\n"
      "    uint64_t bt_free = bt_call_reserved(s, conn, xqc_monotonic_timestamp()); /* Bondtun 17 */\n"
      "    int bt_top = bt_prio_top(s, conn, bt_free, NULL, 0); /* Bondtun 21 */\n",
      "line priority: new flows, look")
patch(WLB,
      "    wlb_bt_call_t        bt_call;\n",
      "    wlb_bt_call_t        bt_call;\n"
      "    uint64_t             bt_prio_moved_us; /* Bondtun 21: a flow last gave way */\n",
      "line priority: state")
patch(WLB,
      "                       xqc_packet_out_t *packet_out, int check_cwnd);\n",
      "                       xqc_packet_out_t *packet_out, int check_cwnd);\n"
      "static void bt_prio_balance(xqc_wlb_scheduler_t *s, xqc_connection_t *conn, uint64_t now_us);\n",
      "line priority: running flows, declared")
patch(WLB,
      "    for (int i = 0; i < WLB_FLOW_TABLE_SIZE; i++) {\n"
      "        wlb_flow_entry_t *e = &s->flows[i];\n",
      "    bt_prio_balance(s, conn, now_us); /* Bondtun 21 */\n"
      "    for (int i = 0; i < WLB_FLOW_TABLE_SIZE; i++) {\n"
      "        wlb_flow_entry_t *e = &s->flows[i];\n",
      "line priority: running flows")
patch(WLB,
      "    xqc_path_ctx_t *bt_best = NULL; /* Bondtun 16: with room or without */\n",
      "    xqc_path_ctx_t *bt_best = NULL; /* Bondtun 16: with room or without */\n"
      "    /* Bondtun 21: stream data goes by priority first; acks and control don't */\n"
      "    xqc_bool_t by_prio = !reinject && (packet_out->po_frame_types & XQC_FRAME_BIT_STREAM);\n"
      "    int best_rank = BT_PRIO_ANY;\n",
      "line priority: streams, look")
patch(WLB,
      "        if (srtt < best_srtt) {\n"
      "            best_srtt = srtt;\n"
      "            best_path = path;\n",
      "        int rank = by_prio ? bt_prio_rank(conn, path) : 0;\n"
      "        if (rank > best_rank || (rank == best_rank && srtt < best_srtt)) {\n"
      "            best_rank = rank;\n"
      "            best_srtt = srtt;\n"
      "            best_path = path;\n",
      "line priority: streams")
append(WLB, open(f"{TOOLS}/engine/line_priority.c").read(), "line priority: the rules")
patch("third_party/xquic/scripts/xquic.lds",
      "        xqc_bondtun_call_off;\n",
      "        xqc_bondtun_call_off;\n"
      "        xqc_bondtun_set_priorities;\n",
      "line priority: exported")

# On both ends: the capsule holds the lines that aren't normal, 9 bytes each,
# the engine's path number and 1 (last) or 2 (first); an empty one: all normal.
PRIO_API = (
      "/* Bondtun 21 (xquic, tools/engine/line_priority.c) */\n"
      "void xqc_bondtun_set_priorities(xqc_connection_t *conn, const uint64_t *paths,\n"
      "                                const int8_t *levels, size_t n);\n"
      "#define BT_CAPSULE_PRIORITY 0x02425420u\n"
      "#define BT_PRIO_MAX 16\n"
      "\n")
patch(CLI,
      "    int primary_path_idx;\n",
      "    int primary_path_idx;\n"
      "    int8_t bt_prio[MQVPN_MAX_PATHS]; /* Bondtun 21: by slot, -1 last, 0 normal, 1 first */\n",
      "line priority: the phone's setting")
patch(CLI,
      "    c->wait_path_id_mask &= ~(1u << idx);\n    p->handle",
      "    c->wait_path_id_mask &= ~(1u << idx);\n    c->bt_prio[idx] = 0;\n    p->handle",
      "line priority: a new line is normal")
patch(CLI,
      "    /* Bondtun 13: the server's bondtun-cc answer (\"\": none) */\n",
      "    /* Bondtun 21: the lines' priorities, as last told to the server, and\n"
      "     * what of that is still to be sent */\n"
      "    uint8_t bt_prio_told[16 * 9];\n"
      "    size_t bt_prio_told_len;\n"
      "    uint8_t bt_prio_out[16 * 9 + 16];\n"
      "    size_t bt_prio_out_len, bt_prio_out_off;\n"
      "    /* Bondtun 13: the server's bondtun-cc answer (\"\": none) */\n",
      "line priority: what the server knows")
patch(CLI,
      "int\nmqvpn_client_tick(mqvpn_client_t *c)\n{\n",
      PRIO_API +
      "/* Puts the lines' priorities in force here, and tells the server once per\n"
      " * change. */\n"
      "static void\n"
      "bt_prio_sync(mqvpn_client_t *c)\n"
      "{\n"
      "    cli_conn_t *conn = c->conn;\n"
      "    if (!conn || !conn->tunnel_ok || !conn->masque_request || !conn->h3_conn) return;\n"
      "    uint64_t ids[BT_PRIO_MAX];\n"
      "    int8_t levels[BT_PRIO_MAX];\n"
      "    uint8_t body[BT_PRIO_MAX * 9];\n"
      "    size_t n = 0;\n"
      "    for (int i = 0; i < c->n_paths && n < BT_PRIO_MAX; i++) {\n"
      "        const path_entry_t *p = &c->paths[i];\n"
      "        if (!c->bt_prio[i] || !p->xquic_path_live) continue;\n"
      "        ids[n] = p->xqc_path_id;\n"
      "        levels[n] = c->bt_prio[i];\n"
      "        for (int b = 0; b < 8; b++) body[n * 9 + b] = (uint8_t)(p->xqc_path_id >> (56 - 8 * b));\n"
      "        body[n * 9 + 8] = c->bt_prio[i] < 0 ? 1 : 2;\n"
      "        n++;\n"
      "    }\n"
      "    if (conn->bt_prio_out_off == conn->bt_prio_out_len &&\n"
      "        (n * 9 != conn->bt_prio_told_len || memcmp(body, conn->bt_prio_told, n * 9) != 0)) {\n"
      "        size_t len = 0;\n"
      "        if (xqc_h3_ext_capsule_encode(conn->bt_prio_out, sizeof(conn->bt_prio_out), &len,\n"
      "                                      BT_CAPSULE_PRIORITY, body, n * 9) != XQC_OK)\n"
      "            return;\n"
      "        xqc_bondtun_set_priorities(xqc_h3_conn_get_xqc_conn(conn->h3_conn), ids, levels, n);\n"
      "        memcpy(conn->bt_prio_told, body, n * 9);\n"
      "        conn->bt_prio_told_len = n * 9;\n"
      "        conn->bt_prio_out_len = len;\n"
      "        conn->bt_prio_out_off = 0;\n"
      "        LOG_I(c, \"line priority: %zu line(s) not normal\", n);\n"
      "    }\n"
      "    if (conn->bt_prio_out_off < conn->bt_prio_out_len) {\n"
      "        ssize_t sent = xqc_h3_request_send_body(\n"
      "            conn->masque_request, conn->bt_prio_out + conn->bt_prio_out_off,\n"
      "            conn->bt_prio_out_len - conn->bt_prio_out_off, 0);\n"
      "        if (sent > 0) conn->bt_prio_out_off += (size_t)sent; /* else: the next tick */\n"
      "    }\n"
      "}\n"
      "\n"
      "/* Bondtun 21: a line's priority: -1 last, 0 normal, 1 first. Set it right after\n"
      " * adding the line, or any time later. Engine thread. */\n"
      "int\n"
      "mqvpn_client_bondtun_set_path_priority(mqvpn_client_t *c, mqvpn_path_handle_t path, int level)\n"
      "{\n"
      "    path_entry_t *p = c ? find_path_by_handle(c, path) : NULL;\n"
      "    if (!p) return MQVPN_ERR_INVALID_ARG;\n"
      "    ASSERT_TICK_THREAD(c);\n"
      "    c->bt_prio[p - c->paths] = (int8_t)(level > 0 ? 1 : level < 0 ? -1 : 0);\n"
      "    bt_prio_sync(c);\n"
      "    return MQVPN_OK;\n"
      "}\n"
      "\n"
      "int\nmqvpn_client_tick(mqvpn_client_t *c)\n{\n",
      "line priority: the phone tells the server")
patch(CLI,
      "    bt_ack_tick(&bt_acks, client_now_us(c), bt_acks_send, c); /* Bondtun 19 */\n",
      "    bt_ack_tick(&bt_acks, client_now_us(c), bt_acks_send, c); /* Bondtun 19 */\n"
      "    bt_prio_sync(c); /* Bondtun 21 */\n",
      "line priority: also when a line comes up")
patch("include/libmqvpn.h",
      "MQVPN_API int mqvpn_client_bondtun_cc_echo(",
      "/* Bondtun (tools/engine-patches.sh 21): a line's priority, -1 last, 0 normal,\n"
      " * 1 first, for uploads and downloads. Engine thread. */\n"
      "MQVPN_API int mqvpn_client_bondtun_set_path_priority(mqvpn_client_t *client,\n"
      "                                                     mqvpn_path_handle_t path, int level);\n"
      "MQVPN_API int mqvpn_client_bondtun_cc_echo(",
      "line priority: for the apps")
patch(SRV,
      "/* CONNECT-IP stream body: capsule reassembly + ADDRESS_REQUEST handling. */\n",
      PRIO_API +
      "static void\n"
      "bt_prio_told(mqvpn_server_t *s, svr_conn_t *conn, const uint8_t *body, size_t len)\n"
      "{\n"
      "    uint64_t ids[BT_PRIO_MAX];\n"
      "    int8_t levels[BT_PRIO_MAX];\n"
      "    if (len % 9 != 0 || len / 9 > BT_PRIO_MAX) return;\n"
      "    size_t n = len / 9;\n"
      "    for (size_t i = 0; i < n; i++) {\n"
      "        ids[i] = 0;\n"
      "        for (int b = 0; b < 8; b++) ids[i] = ids[i] << 8 | body[i * 9 + b];\n"
      "        levels[i] = body[i * 9 + 8] == 2 ? 1 : body[i * 9 + 8] == 1 ? -1 : 0;\n"
      "    }\n"
      "    xqc_bondtun_set_priorities(xqc_h3_conn_get_xqc_conn(conn->h3_conn), ids, levels, n);\n"
      "    LOG_I(s, \"line priority: %zu line(s) not normal (user=%s)\", n, conn->username);\n"
      "}\n"
      "\n"
      "/* CONNECT-IP stream body: capsule reassembly + ADDRESS_REQUEST handling. */\n",
      "line priority: the server reads it")
patch(SRV,
      "            if (xr != XQC_OK) break;\n"
      "\n"
      "            if (cap_type == XQC_H3_CAPSULE_ADDRESS_REQUEST && stream->conn &&\n",
      "            if (xr != XQC_OK) break;\n"
      "\n"
      "            if (cap_type == BT_CAPSULE_PRIORITY && stream->conn && /* Bondtun 21 */\n"
      "                stream->conn->tunnel_established)\n"
      "                bt_prio_told(s, stream->conn, cap_payload, cap_len);\n"
      "            if (cap_type == XQC_H3_CAPSULE_ADDRESS_REQUEST && stream->conn &&\n",
      "line priority: the server follows it")

# 22. How many lines a connection can take over its life. Each line that joins
# gets a number that is never used again, and stock stops at 128: a line that
# comes back after that never works, and once the lines from before it are gone
# nothing does, until the connection is given up as dead and made again. A
# phone moving between networks and borrowed lines gets there in hours. 1024
# here. Both ends keep to their own limit, so with a phone or server that has
# yet to be updated it stays 128. The limit of 256 lines at one time is
# unchanged; it counted every line ever, now those have their own.
patch("src/mqvpn_conn_settings.c",
      "        out->max_path_id_grant_max_value = 128;\n",
      "        out->max_path_id_grant_max_value = 1024; /* Bondtun 22: stock 128 */\n",
      "lines per connection: the server allows 1024")
for near in ("srv.max_path_id_grant_max_value", "cs.max_path_id_grant_max_value"):
    patch("tests/test_conn_settings.c", f"    ASSERT_EQ({near}, 128);\n", f"    ASSERT_EQ({near}, 1024);\n",
          "lines per connection: the engine's test")
patch("third_party/xquic/src/transport/xqc_multipath.h",
      "#define XQC_MAX_PATH_ID_MIRROR_DEFAULT   128\n",
      "#define XQC_MAX_PATH_ID_MIRROR_DEFAULT   1024 /* Bondtun 22: stock 128 */\n",
      "lines per connection: the phone allows 1024")
patch("third_party/xquic/src/transport/xqc_conn.h",
      "    uint64_t abandoned_path_ids[4];\n",
      "    uint64_t abandoned_path_ids[32]; /* Bondtun 22: 2048 bits, stock 256 */\n",
      "lines per connection: room to remember the ones gone")
patch("third_party/xquic/src/transport/xqc_multipath.c",
      "#define XQC_ABANDONED_PATH_BITMAP_BITS  256\n",
      "#define XQC_ABANDONED_PATH_BITMAP_BITS  2048 /* Bondtun 22: abandoned_path_ids[32] */\n"
      "#define BT_PATHS_EVER                   1100 /* Bondtun 22: more than the IDs given out */\n",
      "lines per connection: all of it used")
patch("third_party/xquic/src/transport/xqc_multipath.c",
      "    if (conn->create_path_count >= XQC_PATH_HARD_CAP) {\n",
      "    uint32_t bt_open = 0; /* Bondtun 22: closed lines are on their own list */\n"
      "    xqc_list_head_t *bt_pos;\n"
      "    xqc_list_for_each(bt_pos, &conn->conn_paths_list) {\n"
      "        bt_open++;\n"
      "    }\n"
      "    if (bt_open >= XQC_PATH_HARD_CAP || conn->create_path_count >= BT_PATHS_EVER) {\n",
      "lines per connection: 256 at a time, not ever")

# 23. How much may wait on one line. Stock BBR2 let 1 to 2 seconds of uploads
# pile up in front of a line, and everything else on it waited behind them. At
# most about 100 ms now ([BBR2] max-queue-ms; 0 is stock). A phone's sending only.
# tools/engine/line_queue.c, line_queue_test.c.
patch("third_party/xquic/src/congestion_control/xqc_bbr2.h",
      "} xqc_bbr2_t;",
      "    /* Bondtun (tools/engine-patches.sh 23) */\n"
      "    struct bt_line_queue_s {\n"
      "        uint64_t low[2], low_us;         /* lowest delay: before, and since low_us */\n"
      "        uint64_t acked, rate_us, rate[3]; /* passed on since rate_us; bytes a second before */\n"
      "        uint64_t held_us, held_rtt, clear_us; /* holding back since, the delay then; no queue since */\n"
      "        uint64_t free_until_us, free_for_us;  /* something else fills it: not held back until, for */\n"
      "        uint64_t usual;                       /* what it passes on, fading */\n"
      "    } bt_queue;\n"
      "} xqc_bbr2_t;\n"
      "typedef struct bt_line_queue_s bt_line_queue_t;",
      "queue on a line: what each line keeps")
patch(BBR2, "static void \nxqc_bbr2_set_cwnd(",
      open(f"{TOOLS}/engine/line_queue.c").read() + "static void \nxqc_bbr2_set_cwnd(",
      "queue on a line: the limit")
patch(BBR2,
      "    if (bbr2->rtt_compensation_on) {\n        uint32_t cwnd_for_rttvar;\n",
      "    if (bbr2->rtt_compensation_on && !bt_queue_limited(sampler)) { /* Bondtun 23 */\n"
      "        uint32_t cwnd_for_rttvar;\n",
      "queue on a line: waiting is no reason to send more")
patch(BBR2,
      "        xqc_max(bbr2->congestion_window, xqc_bbr2_min_cwnd);\n\ndone:\n",
      "        xqc_max(bbr2->congestion_window, xqc_bbr2_min_cwnd);\n"
      "    bt_queue_limit(bbr2, sampler); /* Bondtun 23 */\n\ndone:\n",
      "queue on a line: applied")
# 24. A phone keeps its tunnel address when it reconnects. Stock, every new
# connection gets the next address in the pool. A website opens a new
# connection and works, but one an app already had open (Apple's push
# connection, a chat) still uses the old address: both ends drop its packets
# without a word, so messages stop coming in until that app gives up on it.
# The session the server holds for a sleeping phone (section 11) also kept the
# old address busy for 30 minutes. tools/engine/keep_address.c,
# keep_address_test.c.
patch(CLI, "    int bondtun_go_now; /* engine-patches.sh 20: server switched, start at once */\n",
      "    int bondtun_go_now; /* engine-patches.sh 20: server switched, start at once */\n"
      "    char bt_keep_id[33]; /* Bondtun 24: this tunnel's name to the server, random */\n"
      "    uint8_t bt_keep_ip[4]; /* the address it had, 0.0.0.0: none yet */\n",
      "same address: what the phone remembers")
patch(CLI, "                    memcpy(c->assigned_ip, ip_addr, 4);\n",
      "                    memcpy(c->assigned_ip, ip_addr, 4);\n"
      "                    memcpy(c->bt_keep_ip, ip_addr, 4); /* Bondtun 24 */\n",
      "same address: the phone remembers it")
# in this file: it is one of the few built with the encryption library's headers
append("src/mqvpn_engine_keys.c",
       "\n/* Bondtun (tools/engine-patches.sh 24): 32 random hex digits, or \"\". */\n"
       "void mqvpn_bondtun_random_name(char out[33]);\n"
       "\n"
       "void\n"
       "mqvpn_bondtun_random_name(char out[33])\n"
       "{\n"
       "    uint8_t r[16];\n"
       "    out[0] = '\\0';\n"
       "    if (RAND_bytes(r, sizeof r) != 1) return;\n"
       "    for (int i = 0; i < 16; i++) snprintf(out + 2 * i, 3, \"%02x\", r[i]);\n"
       "}\n",
       "same address: a random name")
patch(CLI, '#include "dgram_fq.h"\n',
      '#include "dgram_fq.h"\nvoid mqvpn_bondtun_random_name(char out[33]); /* Bondtun 24: mqvpn_engine_keys.c */\n',
      "same address: the phone sees it")
patch(CLI, "    xqc_http_header_t hdrs[11] = {\n",
      "    char bt_keep[64]; /* Bondtun 24 */\n    xqc_http_header_t hdrs[12] = {\n",
      "same address: room for the header")
patch(CLI,
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 11};\n",
      "    if (!c->bt_keep_id[0]) mqvpn_bondtun_random_name(c->bt_keep_id); /* Bondtun 24 */\n"
      "    if (c->bt_keep_id[0]) {\n"
      "        const uint8_t *a = c->bt_keep_ip;\n"
      "        int n = a[0] ? snprintf(bt_keep, sizeof bt_keep, \"%s;%d.%d.%d.%d\", c->bt_keep_id, a[0], a[1],\n"
      "                                a[2], a[3])\n"
      "                     : snprintf(bt_keep, sizeof bt_keep, \"%s\", c->bt_keep_id);\n"
      "        hdrs[hdr_count].name = (struct iovec){.iov_base = \"bondtun-keep\", .iov_len = 12};\n"
      "        hdrs[hdr_count].value = (struct iovec){.iov_base = bt_keep, .iov_len = (size_t)n};\n"
      "        hdrs[hdr_count].flags = 0;\n"
      "        hdr_count++;\n"
      "    }\n"
      "    xqc_http_headers_t headers = {.headers = hdrs, .count = hdr_count, .capacity = 12};\n",
      "same address: the phone asks for it")
patch(SVRI, "    const char *bt_cc;\n    size_t bt_cc_len;\n",
      "    const char *bt_cc;\n    size_t bt_cc_len;\n"
      "    const char *bt_keep; /* Bondtun 24: bondtun-keep, not owned */\n    size_t bt_keep_len;\n",
      "same address: the request's header")
patch("src/mqvpn_server.c", "    struct in_addr assigned_ip;\n    struct in6_addr assigned_ip6;\n",
      "    struct in_addr assigned_ip;\n    struct in6_addr assigned_ip6;\n"
      "    char bt_keep_id[33]; /* Bondtun 24 */\n    struct in_addr bt_keep_want;\n",
      "same address: what the server remembers")
patch("src/mqvpn_server.c",
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n",
      "        if (h->name.iov_len == 12 && memcmp(h->name.iov_base, \"bondtun-keep\", 12) == 0) {\n"
      "            out->bt_keep = (const char *)h->value.iov_base; /* Bondtun 24 */\n"
      "            out->bt_keep_len = h->value.iov_len;\n"
      "        }\n"
      "        if (h->name.iov_len == 10 && memcmp(h->name.iov_base, \"bondtun-cc\", 10) == 0) {\n",
      "same address: the server reads the header")
patch("src/mqvpn_server.c",
      "/* svr_auth_check matches a login to the first user holding the key, so a later\n",
      open(f"{TOOLS}/engine/keep_address.c").read() +
      "\n/* svr_auth_check matches a login to the first user holding the key, so a later\n",
      "same address: the take-over")
patch("src/mqvpn_server.c",
      "    svr_session_release(s, stream->conn);\n\n"
      "    /* A reserved user's previous session",
      "    svr_session_release(s, stream->conn);\n"
      "    bt_keep_take_over(s, stream->conn, hdrs->bt_keep, hdrs->bt_keep_len); /* Bondtun 24 */\n\n"
      "    /* A reserved user's previous session",
      "same address: the earlier session ends first")
patch("src/mqvpn_server.c",
      "    } else if (mqvpn_addr_pool_alloc(&s->pool, &conn->assigned_ip) < 0) {\n",
      "    } else if (mqvpn_bondtun_addr_pool_take(&s->pool, &conn->bt_keep_want) == 0) {\n"
      "        conn->assigned_ip = conn->bt_keep_want; /* Bondtun 24 */\n"
      "    } else if (mqvpn_addr_pool_alloc(&s->pool, &conn->assigned_ip) < 0) {\n",
      "same address: given back")
patch("src/addr_pool.h",
      "int mqvpn_addr_pool_claim(mqvpn_addr_pool_t *pool, const struct in_addr *addr);\n",
      "int mqvpn_addr_pool_claim(mqvpn_addr_pool_t *pool, const struct in_addr *addr);\n"
      "/* Bondtun 24: this very address, if it is free and nobody's reserved one; -1 if not. */\n"
      "int mqvpn_bondtun_addr_pool_take(mqvpn_addr_pool_t *pool, const struct in_addr *addr);\n",
      "same address: the pool, declared")
append("src/addr_pool.c",
       "\n/* Bondtun (tools/engine-patches.sh 24) */\n"
       "int\n"
       "mqvpn_bondtun_addr_pool_take(mqvpn_addr_pool_t *pool, const struct in_addr *addr)\n"
       "{\n"
       "    uint32_t off = mqvpn_addr_pool_offset(pool, addr);\n"
       "    if (off == 0 || pool->reserved[off] || pool->used[off]) return -1;\n"
       "    pool->used[off] = 1;\n"
       "    return 0;\n"
       "}\n",
       "same address: the pool gives it back")
PY
