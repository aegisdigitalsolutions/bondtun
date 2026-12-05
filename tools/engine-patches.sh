#!/usr/bin/env bash
# Bondtun's changes to the pinned engine source (engine.lock). CI runs this
# right after checking the engine out, before building it for the phones; the
# server keeps the stock engine. Each change stops the build if the source no
# longer looks as expected, so a new engine pin can't drop one silently.
#   tools/engine-patches.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=${1:-engine/mqvpn}

python3 - "$E" <<'PY'
import sys

E = sys.argv[1]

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
# 150 ms at 2.3 Mbit/s and 10 ms at 30 Mbit/s.
patch("src/mqvpn_conn_settings.h",
      "#  define MQVPN_DGRAM_UNSENT_PACKETS 256\n",
      "#  define MQVPN_DGRAM_UNSENT_PACKETS 32\n",
      "shared datagram queue 256 -> 32 packets")

# 2. Both queue sizes as settings (profile keys upload-queue and
# upload-fair-queue-kb): the app sets them before connecting; 0 keeps the
# built-in value, so the S26 (which never calls this) gets the one above.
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
      "        mqvpn_bondtun_dgram_unsent ? mqvpn_bondtun_dgram_unsent : MQVPN_DGRAM_UNSENT_PACKETS;\n",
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
PY
