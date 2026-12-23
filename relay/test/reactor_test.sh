#!/usr/bin/env bash
# Builds and runs reactor_test.c (the S26 borrowing a line) against the real
# engine. The engine must be built (its ./build.sh) with Bondtun's changes
# (tools/engine-patches.sh, then tools/android-patches.sh).
#   relay/test/reactor_test.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=$(cd "${1:-engine/mqvpn}" && pwd)
R=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
X=$E/third_party/xquic
S=$X/third_party/boringssl
INC=(-I"$E/include" -I"$E/src" -I"$E/src/platform/android" -I"$R" -I"$S/include")
mapfile -t LIBS < <(find "$E/build" -name 'libmqvpn*.a' -o -name 'liblwip_core.a' | grep -v _test)
LIBS+=("$X/build/libxquic-static.a" "$(find "$S/build" -name libssl.a | head -1)" "$(find "$S/build" -name libcrypto.a | head -1)")
cc -g -O1 -w "${INC[@]}" -o "$W/harness" "$R/test/harness.c" "$R/bt_relay.c" \
  -Wl,--start-group "${LIBS[@]}" -Wl,--end-group -lpthread -ldl -lm -lstdc++
cc -g -O1 -Wall -Wextra -fsanitize=address,undefined "${INC[@]}" -o "$W/reactor_test" \
  "$R/test/reactor_test.c" "$E/src/platform/android/reactor.c" "$R/bt_relay.c" \
  -Wl,--start-group "${LIBS[@]}" -Wl,--end-group -lpthread -ldl -lm -lstdc++
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
  -keyout "$W/key.pem" -out "$W/cert.pem" 2>/dev/null
PORT=${PORT:-24433}
"$W/harness" server "$PORT" "$W/cert.pem" "$W/key.pem" testkey 2>"$W/server.log" &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; rm -rf "$W"' EXIT
sleep 1
"$W/reactor_test" "$PORT" testkey
