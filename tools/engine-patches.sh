#!/usr/bin/env bash
# Bondtun's changes to the pinned engine source (engine.lock). CI runs this
# right after checking the engine out, before building it for the phones; the
# server keeps the stock engine. Each change stops the build if the source no
# longer looks as expected, so a new engine pin can't drop one silently.
#   tools/engine-patches.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=${1:-engine/mqvpn}

# Upload delay under load ("Gaming Optimization" in Surge terms).
# Packets wait in one shared first-in-first-out queue of up to N packets;
# past it the engine's fair queue serves every connection in turn. Stock N
# is 256, tuned for 50+20 Mbit/s links. On a 2-4 Mbit/s phone uplink that is
# over a second of shared queue, so call audio waited behind uploads (robot
# voice) and upload ping reached 3.6 s. At 32 the shared part drains in about
# 150 ms at 2.3 Mbit/s and 10 ms at 30 Mbit/s, and small call and game
# packets go next instead of last.
f="$E/src/mqvpn_conn_settings.h"
if ! grep -q 'define MQVPN_DGRAM_UNSENT_PACKETS 256$' "$f"; then
  echo "::error::engine-patches: 'define MQVPN_DGRAM_UNSENT_PACKETS 256' not found in $f"
  exit 1
fi
sed -i.orig 's/define MQVPN_DGRAM_UNSENT_PACKETS 256$/define MQVPN_DGRAM_UNSENT_PACKETS 32/' "$f"
rm -f "$f.orig"
grep -q 'define MQVPN_DGRAM_UNSENT_PACKETS 32$' "$f"
echo "engine-patches: shared datagram queue 256 -> 32 packets"
