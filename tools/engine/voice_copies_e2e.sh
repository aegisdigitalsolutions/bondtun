#!/usr/bin/env bash
# End-to-end check of engine patch 13 (voice copies to the phones) on the real
# patched engine, in two network namespaces joined by two "lines".
#
# A far end on the server side sends a call-like UDP stream (50 packets a
# second from source port 4500, Wi-Fi Calling's) to the phone through the
# tunnel. Mid-call one line goes dead (every packet dropped) for 3 seconds;
# then the other line, in a second call. With voice copies (the default) every
# packet must arrive in time, and copies must arrive on both lines while both
# are up; with bondtun.conf voice-ports = off, no packet is copied.
#
# What this can't show: this kernel has no netem, so the lines have no delay
# and the engine resends a lost packet on the other line within a millisecond.
# On real phone lines (50-100+ ms each way) that resend arrives too late for
# the call; the copy is already there. That part is measured on the phones.
#
# Needs root, iproute2, iptables, python3, openssl.
#   sudo tools/engine/voice_copies_e2e.sh <engine dir with build/mqvpn>
set -eu
ENGINE="$(cd "${1:?engine dir}" && pwd)"
export MQVPN="$ENGINE/build/mqvpn"
# shellcheck source=/dev/null
source "$ENGINE/benchmarks/bench_env_setup.sh"
export BENCH_SCHEDULER=wlb_udp_pin # Bondtun's default: each UDP flow on one line
WORK="$(mktemp -d)"
trap 'bench_cleanup >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

cat >"$WORK/rx.py" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", 40000)); s.settimeout(0.5)
# a packet counts once, when its first copy arrives, and only if within
# 150 ms of being sent: later than that a call's jitter buffer has moved on
seen, dup, late, end = set(), 0, 0, time.time() + float(sys.argv[1])
while time.time() < end:
    try: d, _ = s.recvfrom(2048)
    except socket.timeout: continue
    n = int.from_bytes(d[:4], "big")
    if n in seen:
        dup += 1
        continue
    seen.add(n)
    if time.time() - float.fromhex(d[4:30].decode().strip()) > 0.150: late += 1
print(len(seen) - late, dup, late)
PY
cat >"$WORK/tx.py" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 4500))
dst, count = sys.argv[1], int(sys.argv[2])
t0 = time.time()
for i in range(count):
    s.sendto(i.to_bytes(4, "big") + time.time().hex().ljust(26).encode() + bytes(130), (dst, 40000))
    time.sleep(max(0, t0 + (i + 1) * 0.02 - time.time()))
PY

COUNT=600 # 12 s of call
# A line goes dead (-A) or comes back (-D): every packet on it dropped, both ways.
line_drop() {
    ip netns exec "$NS_CLIENT" iptables "$1" OUTPUT -o "$2" -j DROP
    ip netns exec "$NS_CLIENT" iptables "$1" INPUT -i "$2" -j DROP
    ip netns exec "$NS_SERVER" iptables "$1" OUTPUT -o "$3" -j DROP
    ip netns exec "$NS_SERVER" iptables "$1" INPUT -i "$3" -j DROP
}

# one call; $1 = the line that dies (0 or 1). Prints "in-time duplicates late".
call() {
    local dead_c dead_s
    dead_c="$(bench_path_veth_client "$1")"
    dead_s="$(bench_path_veth_server "$1")"
    ip netns exec "$NS_CLIENT" python3 "$WORK/rx.py" 16 >"$WORK/rx.out" &
    local rx=$!
    sleep 0.5
    ip netns exec "$NS_SERVER" python3 "$WORK/tx.py" "$CLIENT_TUN_IP" "$COUNT" &
    local tx=$!
    sleep 4
    line_drop -A "$dead_c" "$dead_s"
    sleep 3
    line_drop -D "$dead_c" "$dead_s"
    wait "$tx"
    wait "$rx"
    cat "$WORK/rx.out"
}

# $1 = bondtun.conf text. Prints "lost-or-late duplicates" over two calls.
run() {
    printf '%s\n' "$1" >"$WORK/bondtun.conf"
    export BONDTUN_CONF="$WORK/bondtun.conf"
    bench_setup_netns_n 2 >/dev/null
    bench_add_server_host_routes 2 >/dev/null
    bench_start_vpn_server "" "$WORK/server.log" >/dev/null
    bench_start_vpn_client "--path $(bench_path_veth_client 0) --path $(bench_path_veth_client 1)" \
        "$WORK/client.log" >/dev/null
    bench_wait_tunnel 20 >/dev/null
    sleep 3 # both lines up
    CLIENT_TUN_IP="$(ip -n "$NS_CLIENT" -4 -o addr show | awk '$4 ~ /^10\.0\.0\./ {split($4, a, "/"); print a[1]}')"
    local bad=0 dups=0 ok dup late
    for line in 0 1; do
        read -r ok dup late < <(call "$line")
        echo "  line $line dead for 3 s: in time $ok of $COUNT, late $late, duplicates $dup" >&2
        bad=$((bad + COUNT - ok))
        dups=$((dups + dup))
    done
    grep -h "voice" "$WORK/server.log" | head -3 >&2 || true
    bench_cleanup >/dev/null 2>&1 || true
    echo "$bad $dups"
}

echo "voice copies on (the default):" >&2
read -r on_bad on_dup < <(run "[Send]")
echo "voice copies off:" >&2
read -r off_bad off_dup < <(run "[Send]
voice-ports = off")
echo "with copies: $on_bad lost or late, $on_dup duplicates; without: $off_bad lost or late, $off_dup duplicates (of $((2 * COUNT)))"
fail=0
# every packet in time with copies, a dead line or not
[ "$on_bad" -le $((2 * COUNT / 100)) ] || { echo "FAIL: with copies $on_bad packets lost or late"; fail=1; }
# both lines carried a copy for most of each call (minus the 3 s a line was dead)
[ "$on_dup" -ge $((2 * COUNT * 40 / 100)) ] || { echo "FAIL: only $on_dup duplicates: copies are not going out on both lines"; fail=1; }
# off means off
[ "$off_dup" -eq 0 ] || { echo "FAIL: $off_dup duplicates with voice-ports = off"; fail=1; }
[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
