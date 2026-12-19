#!/usr/bin/env bash
# Bondtun: run the server on Bondtun's own build of the engine (the pinned mqvpn
# the phones run, with tools/engine-patches.sh) instead of the stock release.
# The keys, users and settings in /etc/mqvpn stay as they are, and so does the
# service. It adds /etc/mqvpn/bondtun.conf: the server's own [BBR2] / [BBR]
# numbers and [Send] (budget, queues, hold limit) for what it sends, your
# downloads. With that file left as written, the server sends as stock does.
#
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/server-engine.sh | bash
#   ... | bash -s -- --rollback     back to the engine that was there before
#   ... | bash -s -- --auto         update only if Bondtun's engine changed
#
# After the first run the server keeps its engine current by itself: a daily
# timer (bondtun-engine-update, 09:30 UTC, the US night) runs the latest copy
# of this script with --auto, which rebuilds only when engine.lock,
# tools/engine-patches.sh or tools/engine changed on main, and puts the engine
# it had back if the new one doesn't stay up. Turn it off with
# systemctl disable --now bondtun-engine-update.timer. (The first build takes
# a few minutes, later ones less.) Root only. The server is down only for the few
# seconds of the swap; if it doesn't come back up, the old engine goes back in.
#   BONDTUN_REF   Bondtun branch to build from (default main)
#   BONDTUN_SRC   a Bondtun checkout to use instead of downloading one
#   BONDTUN_WORK  where to build (default /opt/bondtun-engine)
#   --build-only  build and stop (CI)
set -euo pipefail

WORK=${BONDTUN_WORK:-/opt/bondtun-engine}
REF=${BONDTUN_REF:-main}
PREFIX=/usr/local
STOCK=/var/lib/bondtun/stock-engine   # what the first switch replaced, for --rollback
PREV=/var/lib/bondtun/prev-engine     # the engine before the last swap, for a failed update
BUILT=/var/lib/bondtun/engine-built   # which engine inputs the running engine was built from
RAW=https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools
CONF=/etc/mqvpn/bondtun.conf
UNIT=mqvpn-server
# What the stock installer puts in $PREFIX for the server (and libmqvpn.so*).
PARTS="bin/mqvpn bin/mqvpn-server-info lib/libxquic.so lib/mqvpn/mqvpn-server-nat.sh lib/mqvpn/mqvpn-nat-config"

say() { printf '== %s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 1; }

# The server is up and stays up: active, and the same process a few seconds on
# (systemd restarts a crashing server, which would also read as active).
server_stays_up() {
  local pid
  sleep 2
  pid=$(systemctl show -p MainPID --value "$UNIT")
  sleep 4
  systemctl is-active --quiet "$UNIT" && [ "$pid" != 0 ] && [ "$pid" = "$(systemctl show -p MainPID --value "$UNIT")" ]
}

put_back() {
  local from=$1
  ( cd "$from" && find . \( -type f -o -type l \) ! -name .saved ) | while read -r f; do
    cp -P --remove-destination "$from/$f" "$PREFIX/${f#./}"
  done
  ldconfig
}

put_back_stock() { put_back "$STOCK"; }

# The server comes back by itself, however it stops: systemd restarts it after
# any exit or crash, never gives up, and starts it at boot.
keep_up() {
  mkdir -p "/etc/systemd/system/$UNIT.service.d"
  printf '[Unit]\nStartLimitIntervalSec=0\n\n[Service]\nRestart=always\nRestartSec=2\n' \
    >"/etc/systemd/system/$UNIT.service.d/bondtun-keep-up.conf"
  systemctl daemon-reload </dev/null
  systemctl enable "$UNIT" </dev/null >/dev/null 2>&1 || true
}

rollback() {
  [ -e "$STOCK/.saved" ] || die "No earlier engine was saved here, so there is nothing to go back to."
  say "Putting the earlier engine back"
  keep_up
  systemctl stop "$UNIT" </dev/null
  put_back_stock
  systemctl reset-failed "$UNIT" </dev/null 2>&1 || true
  systemctl start "$UNIT" </dev/null
  server_stays_up || { journalctl -u "$UNIT" -n 30 --no-pager; die "The server didn't stay up on the earlier engine either."; }
  echo "Back on the earlier engine: $("$PREFIX/bin/mqvpn" --version 2>/dev/null | head -1)"
}

build() {
  say "Build tools"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq </dev/null
  apt-get install -y -qq build-essential cmake git libevent-dev python3 ca-certificates </dev/null >/dev/null
  mkdir -p "$WORK"

  fetch_src
  # shellcheck disable=SC1091
  . "$SRC/engine.lock" # MQVPN_REPO, MQVPN_REF
  echo "Bondtun $(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo "(local copy)"), engine ${MQVPN_REF:0:7}"
  build_from_src
}

# The Bondtun source to build from: BONDTUN_SRC, or main fetched into $WORK.
fetch_src() {
  say "Bondtun ($REF)"
  mkdir -p "$WORK"
  if [ -n "${BONDTUN_SRC:-}" ]; then
    SRC=$BONDTUN_SRC
  else
    SRC=$WORK/bondtun
    if [ -d "$SRC/.git" ]; then
      git -C "$SRC" fetch -q --depth 1 origin "$REF" </dev/null
      git -C "$SRC" checkout -q -f FETCH_HEAD </dev/null
    else
      git clone -q --depth 1 --branch "$REF" https://github.com/aegisdigitalsolutions/bondtun "$SRC" </dev/null
    fi
  fi
}

# What the engine is built from, as one line: changes only when they do.
engine_inputs() {
  (cd "$SRC" && cat engine.lock tools/engine-patches.sh && find tools/engine -type f | LC_ALL=C sort | xargs cat) |
    sha256sum | cut -d' ' -f1
}

build_from_src() {
  say "Engine source"
  ENG=$WORK/mqvpn
  [ -d "$ENG/.git" ] || git clone -q "$MQVPN_REPO" "$ENG" </dev/null
  # Bondtun's changes edit files in place: start from clean sources each time.
  git -C "$ENG" submodule foreach -q --recursive 'git reset -q --hard' </dev/null 2>/dev/null || true
  git -C "$ENG" fetch -q origin "$MQVPN_REF" </dev/null 2>/dev/null || git -C "$ENG" fetch -q origin </dev/null
  git -C "$ENG" checkout -q -f "$MQVPN_REF" </dev/null
  git -C "$ENG" submodule sync -q --recursive </dev/null
  git -C "$ENG" submodule update -q --init --recursive --force </dev/null
  git -C "$ENG" reset -q --hard </dev/null

  say "Bondtun's engine changes"
  bash "$SRC/tools/engine-patches.sh" "$ENG" >"$WORK/patches.log" 2>&1 </dev/null || {
    cat "$WORK/patches.log"
    die "Bondtun's changes didn't apply to this engine. The server is unchanged."
  }
  echo "$(grep -c '^engine-patches:' "$WORK/patches.log") changes applied"

  say "Building (a few minutes the first time)"
  local swap="" ok=1
  if [ "$(awk '/^MemTotal/ {print $2}' /proc/meminfo)" -lt 1900000 ] &&
     [ "$(awk '/^SwapTotal/ {print $2}' /proc/meminfo)" -lt 1000000 ]; then
    # A small server: room for the build, taken away again afterwards.
    swap=$WORK/build.swap
    if fallocate -l 2G "$swap" && chmod 600 "$swap" && mkswap "$swap" >/dev/null && swapon "$swap"; then :; else rm -f "$swap"; swap=""; fi
  fi
  (cd "$ENG" && ./build.sh) >"$WORK/build.log" 2>&1 </dev/null || ok=0
  if [ -n "$swap" ]; then swapoff "$swap" || true; rm -f "$swap"; fi
  if [ "$ok" = 0 ]; then
    tail -40 "$WORK/build.log"
    die "The build failed (all of it: $WORK/build.log). The server is unchanged."
  fi
  grep -q "bondtun.conf" "$ENG/build/mqvpn" || die "The build is missing Bondtun's changes. The server is unchanged."

  STAGE=$WORK/stage
  rm -rf "$STAGE"
  DESTDIR="$STAGE" cmake --install "$ENG/build" --prefix "$PREFIX" >/dev/null </dev/null
  for p in $PARTS; do
    [ -e "$STAGE$PREFIX/$p" ] || die "The build has no $p. The server is unchanged."
  done

  # The template's [BBR2] / [BBR] lines: every number with the engine's own value.
  NUMBERS=""
  local bssl=$ENG/third_party/xquic/third_party/boringssl/build
  if cc -O1 -o "$WORK/cc-list" "$SRC/tools/engine/cc_knobs_list.c" \
       "$ENG/third_party/xquic/build/libxquic-static.a" \
       "$(find "$bssl" -name libssl.a | head -1)" "$(find "$bssl" -name libcrypto.a | head -1)" \
       -lm -lpthread -ldl -lstdc++ >"$WORK/cc-list.log" 2>&1 </dev/null; then
    NUMBERS=$("$WORK/cc-list" <"$SRC/tools/engine/cc_knobs.tsv" || true)
  fi
}

write_conf() {
  [ -f "$CONF" ] && return 0
  {
    cat <<'EOF'
# Bondtun: the server's own sending, which is your downloads.
# A line left commented out (or left out) is the engine's own, shown here, so
# as written this file changes nothing. Take the # off a line and set your own.
# After a change: systemctl reset-failed mqvpn-server; systemctl restart mqvpn-server
# (systemd refuses a 4th start within a minute unless reset-failed comes first).
# The log says what it took: journalctl -u mqvpn-server --no-pager | grep bondtun.conf
#
# [BBR2] and [BBR]: the same numbers as a phone's profile, for the congestion
# control in /etc/mqvpn/server.conf ([Multipath] CC = bbr2, the engine's own,
# or bbr, cubic, none). They apply to everything the server sends.
EOF
    if [ -n "$NUMBERS" ]; then
      printf '%s\n' "$NUMBERS"
    else
      printf '\n[BBR2]\n# loss-threshold = 2\n\n[BBR]\n# cwnd-gain = 2.5\n'
    fi
    cat <<'EOF'

# [Send]: for everything the server sends, all your devices together.
#   limit-mbps         a cap, Mbit/s (0: none)
#   follow-percent     send at this % of what your devices confirmed getting
#                      lately (the best 100 ms of follow-window-ms); over 100
#                      keeps finding more, under 100 backs off (0: off)
#   follow-window-ms   100 to 10000
#   follow-start-mbps  the rate before anything is confirmed
#   burst-kb           how much may go at once
#   queue              packets waiting for the lines, per device (phones: 32)
#   fair-queue-kb      per device, past the queue, shared fairly between flows
#   hold-limit         MB a device's connection may hold, sent or waiting
#                      (the engine's own: 16384 packets, about 34 MB)
[Send]
# limit-mbps = 0
# follow-percent = 0
# follow-window-ms = 1000
# follow-start-mbps = 10
# burst-kb = 64
# queue = 256
# fair-queue-kb = 256
# hold-limit = 34
EOF
  } >"$CONF"
}

switch() {
  if [ ! -x "$PREFIX/bin/mqvpn" ] || [ ! -f /etc/mqvpn/server.conf ]; then
    die "Set the server up first (tools/exit-server.sh), then run this."
  fi
  systemctl cat "$UNIT" 2>/dev/null </dev/null | grep -q "^ExecStart=$PREFIX/bin/mqvpn " ||
    die "$UNIT doesn't run $PREFIX/bin/mqvpn, which is where this puts the engine. Nothing changed."
  build

  say "Swapping the engine"
  if [ ! -e "$STOCK/.saved" ]; then
    for p in $PARTS; do
      if [ -e "$PREFIX/$p" ]; then
        mkdir -p "$STOCK/$(dirname "$p")"
        cp -P "$PREFIX/$p" "$STOCK/$p"
      fi
    done
    mkdir -p "$STOCK/lib"
    for f in "$PREFIX"/lib/libmqvpn.so*; do
      [ -e "$f" ] && cp -P "$f" "$STOCK/lib/"
    done
    touch "$STOCK/.saved"
    echo "The engine it had is kept in $STOCK"
  fi
  write_conf
  keep_up
  # the engine running now, so a failed update goes back to it, not to stock
  rm -rf "$PREV"
  for p in $PARTS; do
    if [ -e "$PREFIX/$p" ]; then
      mkdir -p "$PREV/$(dirname "$p")"
      cp -P "$PREFIX/$p" "$PREV/$p"
    fi
  done
  mkdir -p "$PREV/lib"
  for f in "$PREFIX"/lib/libmqvpn.so*; do
    [ -e "$f" ] && cp -P "$f" "$PREV/lib/"
  done
  systemctl stop "$UNIT" </dev/null
  for p in $PARTS; do
    case "$p" in
      bin/* | lib/mqvpn/*) install -D -m 755 "$STAGE$PREFIX/$p" "$PREFIX/$p" ;;
      *) install -D -m 644 "$STAGE$PREFIX/$p" "$PREFIX/$p" ;;
    esac
  done
  for f in "$STAGE$PREFIX"/lib/libmqvpn.so*; do
    [ -e "$f" ] && cp -P --remove-destination "$f" "$PREFIX/lib/"
  done
  ldconfig
  systemctl reset-failed "$UNIT" </dev/null 2>&1 || true
  systemctl start "$UNIT" </dev/null || true
  if ! server_stays_up; then
    journalctl -u "$UNIT" -n 30 --no-pager
    echo "The server didn't stay up on Bondtun's engine, so the earlier one goes back in." >&2
    systemctl stop "$UNIT" </dev/null || true
    put_back "$PREV"
    # an update that won't stay up isn't tried again until the engine changes again
    engine_inputs >"$BUILT.failed" 2>/dev/null || true
    systemctl reset-failed "$UNIT" </dev/null 2>&1 || true
    systemctl start "$UNIT" </dev/null || true
    exit 1
  fi
  journalctl -u "$UNIT" --since "-1min" --no-pager | grep "bondtun.conf" | tail -6 || true
  echo "Running on Bondtun's engine: $("$PREFIX/bin/mqvpn" --version 2>/dev/null | head -1), mqvpn ${MQVPN_REF:0:7} with Bondtun's changes."
  echo "The server's own sending: $CONF"
  mkdir -p "$(dirname "$BUILT")"
  engine_inputs >"$BUILT"
  auto_timer
}

# Daily: the latest copy of this script, with --auto.
auto_timer() {
  mkdir -p /var/lib/bondtun
  cat >/etc/systemd/system/bondtun-engine-update.service <<UNITFILE
[Unit]
Description=Bondtun: rebuild the server engine when Bondtun's engine changed
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'curl -fsSL $RAW/server-engine.sh -o /var/lib/bondtun/server-engine.sh && exec bash /var/lib/bondtun/server-engine.sh --auto'
TimeoutStartSec=3600
Nice=10
UNITFILE
  cat >/etc/systemd/system/bondtun-engine-update.timer <<'UNITFILE'
[Unit]
Description=Bondtun: check for a new server engine daily (US night)

[Timer]
OnCalendar=*-*-* 09:30:00 UTC
RandomizedDelaySec=20min
Persistent=true

[Install]
WantedBy=timers.target
UNITFILE
  systemctl daemon-reload </dev/null
  systemctl enable --now bondtun-engine-update.timer </dev/null >/dev/null 2>&1 || true
  echo "Keeps itself current: bondtun-engine-update.timer (daily, 09:30 UTC)"
}

# The big socket buffers tools/exit-server.sh sets (UDP drops when they're
# small), saved so they come back after a reboot. A server set up before that
# step had them live only, or not at all. Never lowers a value already larger.
keep_buffers() {
  local f=${BONDTUN_SYSCTL_FILE:-/etc/sysctl.d/99-bondtun-wide-open.conf} k want have out=""
  [ -f "$f" ] && return 0
  for kv in net.core.rmem_max=67108864 net.core.wmem_max=67108864 \
            net.core.rmem_default=16777216 net.core.wmem_default=16777216 \
            net.core.netdev_max_backlog=30000; do
    k=${kv%%=*}; want=${kv#*=}
    have=$(cat "/proc/sys/${k//.//}" 2>/dev/null || echo 0)
    [ "$have" -gt "$want" ] 2>/dev/null && want=$have
    out+="$k = $want"$'\n'
  done
  printf '# Bondtun (tools/exit-server.sh): wide open\n%s' "$out" >"$f"
  sysctl -q -p "$f" </dev/null >/dev/null 2>&1 || true
  echo "Socket buffers saved for reboots: $f"
}

# The recorder (bondtun-watch), where it is installed, kept to main's copy:
# only the recorder restarts, never the engine. Its log stays.
keep_recorder() {
  local bin=${BONDTUN_WATCH_BIN:-/usr/local/bin/bondtun-watch} new=$SRC/tools/bondtun-watch.py
  [ -f "$bin" ] && [ -f "$new" ] || return 0
  cmp -s "$bin" "$new" && return 0
  python3 -m py_compile "$new" 2>/dev/null || { echo "Recorder on main doesn't compile; keeping this one."; return 0; }
  install -m 755 "$new" "$bin"
  systemctl try-restart bondtun-watch </dev/null >/dev/null 2>&1 || true
  echo "Recorder updated to main's copy: $bin"
}

# --auto: rebuild and swap only when the engine's inputs changed on main.
auto() {
  { [ -x "$PREFIX/bin/mqvpn" ] && grep -q "bondtun.conf" "$PREFIX/bin/mqvpn"; } ||
    die "This server isn't on Bondtun's engine; --auto only keeps it current."
  keep_buffers
  fetch_src
  keep_recorder
  local want
  want=$(engine_inputs)
  if [ -f "$BUILT" ] && [ "$(cat "$BUILT")" = "$want" ]; then
    echo "Engine already current ($(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo local))."
    return 0
  fi
  if [ -f "$BUILT.failed" ] && [ "$(cat "$BUILT.failed")" = "$want" ]; then
    echo "This engine didn't stay up last time; waiting for the next change."
    return 0
  fi
  echo "Bondtun's engine changed: updating"
  switch
}

main() {
  local mode=switch a
  for a in "$@"; do
    case "$a" in
      --rollback) mode=rollback ;;
      --build-only) mode=build ;;
      --auto) mode=auto ;;
      *) die "Unknown option: $a (--rollback, --build-only or --auto)" ;;
    esac
  done
  [ "$(id -u)" = 0 ] || die "Run it as root."
  case "$mode" in
    rollback) rollback ;;
    build)
      build # (not in an && list: errexit would be off inside it)
      echo "Built: $ENG/build/mqvpn"
      ;;
    switch) switch ;;
    auto) auto ;;
  esac
}

# Everything above is read before any of it runs, so a cut-off download does
# nothing, and nothing run below can read the rest of the script from a pipe.
main "$@"
