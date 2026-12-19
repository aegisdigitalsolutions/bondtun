#!/bin/bash
# Bondtun server health check: is it running, will it come back by itself after
# a crash or a reboot, and is anything about to bite. Prints OK / WARN / FAIL.
#
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/server-health.sh | sudo bash
#
# It changes nothing about how the server sends or tunes: not bondtun.conf,
# not server.conf, not the congestion settings, and bondtun-tune stays as it
# is. The only things it fixes (each one printed as FIXED) are gaps that would
# make what is running right now NOT come back after a reboot or a crash:
#   - a Bondtun service that is running but not enabled at boot
#   - the engine's restart-on-crash drop-in, if it is missing
#   - IP forwarding on now but not saved for the next boot
#   - the system log kept in memory only (lost at reboot; needed after outages)
# Run with --check-only to fix nothing.
FIX=1; [ "${1:-}" = "--check-only" ] && FIX=0
U=mqvpn-server
n_ok=0; n_warn=0; n_fail=0; n_fix=0
ok()   { n_ok=$((n_ok+1));     printf 'OK    %s\n' "$*"; }
warn() { n_warn=$((n_warn+1)); printf 'WARN  %s\n' "$*"; }
fail() { n_fail=$((n_fail+1)); printf 'FAIL  %s\n' "$*"; }
fixed(){ n_fix=$((n_fix+1));   printf 'FIXED %s\n' "$*"; }
s()    { printf '\n== %s\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Run as root (sudo)."; exit 1; }

s "Engine (mqvpn-server)"
if systemctl is-active -q $U; then
  since=$(systemctl show $U -p ActiveEnterTimestamp --value)
  ok "running since $since (restarts by systemd: $(systemctl show $U -p NRestarts --value))"
else
  fail "NOT running: $(systemctl is-active $U)"; journalctl -u $U -n 15 --no-pager
fi
p1=$(systemctl show -p MainPID --value $U); sleep 4; p2=$(systemctl show -p MainPID --value $U)
if [ "$p1" != 0 ] && [ "$p1" = "$p2" ]; then ok "stays up (same process for 4 s)"; else fail "crash-looping (process $p1 -> $p2)"; fi
port=$(ss -ulpnH 2>/dev/null | awk '/"mqvpn"/ {sub(/.*:/,"",$4); print $4; exit}')
[ -n "$port" ] && ok "listening on UDP $port" || fail "engine is not listening on any UDP port"
crashes=$(journalctl -u $U --since -24h --no-pager 2>/dev/null | grep -ciE "segfault|core dumped|abort|main process exited")
[ "${crashes:-0}" = 0 ] && ok "no crashes in the last 24 h" || warn "$crashes crash/exit lines in the last 24 h (last ones below)"
[ "${crashes:-0}" = 0 ] || journalctl -u $U --since -24h --no-pager | grep -iE "segfault|core dumped|abort|main process exited" | tail -5
ls -l --time-style=+%F\ %R /usr/local/bin/mqvpn 2>/dev/null | awk '{print "      engine built " $6 " " $7}'

s "Comes back by itself (crash and reboot)"
if systemctl show $U -p Restart --value | grep -q always; then ok "restart-on-crash: always"
elif [ $FIX = 1 ]; then
  mkdir -p /etc/systemd/system/$U.service.d
  printf '[Unit]\nStartLimitIntervalSec=0\n\n[Service]\nRestart=always\nRestartSec=2\n' >/etc/systemd/system/$U.service.d/bondtun-keep-up.conf
  systemctl daemon-reload; fixed "restart-on-crash drop-in put back (takes effect without a restart)"
else fail "engine is NOT restarted if it crashes"; fi
for unit in $U bondtun-watch bondtun-agent bondtun-engine-update.timer; do
  systemctl cat "$unit" >/dev/null 2>&1 || { [ "$unit" = $U ] && fail "$unit not installed"; continue; }
  en=$(systemctl is-enabled "$unit" 2>/dev/null)
  act=$(systemctl is-active "$unit" 2>/dev/null)
  if [ "$en" = enabled ]; then ok "$unit starts at boot (now: $act)"
  elif [ $FIX = 1 ] && [ "$act" = active ]; then systemctl enable "$unit" >/dev/null 2>&1 && fixed "$unit enabled at boot (it was running but would not come back after a reboot)"
  else warn "$unit is $en at boot, $act now"; fi
done
case "$(systemctl is-active bondtun-tune 2>/dev/null)/$(cat /etc/mqvpn/tune-mode 2>/dev/null)" in
  active/*) warn "bondtun-tune is RUNNING (mode: $(cat /etc/mqvpn/tune-mode 2>/dev/null || echo default)). It was turned off on Dec 17." ;;
  */off|inactive/*|unknown/*|failed/*) ok "bondtun-tune off, as left on Dec 17 (no automatic changes)" ;;
esac
if [ "$(sysctl -n net.ipv4.ip_forward)" = 1 ]; then
  if grep -rqsE '^\s*net\.ipv4\.ip_forward\s*=\s*1' /etc/sysctl.conf /etc/sysctl.d/ /usr/lib/sysctl.d/ \
     || systemctl cat $U 2>/dev/null | grep -qE 'nat|ip_forward'; then ok "IP forwarding on, and set again at boot"
  elif [ $FIX = 1 ]; then echo 'net.ipv4.ip_forward = 1' >/etc/sysctl.d/90-bondtun-forward.conf; fixed "IP forwarding saved for the next boot"
  else warn "IP forwarding is on now but NOT saved for the next boot"; fi
else fail "IP forwarding is OFF: phones connect but get no internet"; fi
rmem=$(sysctl -n net.core.rmem_max)
if grep -qs 'bondtun' /etc/sysctl.d/99-bondtun-wide-open.conf; then ok "big network buffers saved for boot (live now: $((rmem/1048576)) MB)"
elif [ "$rmem" -ge 67108864 ]; then warn "big network buffers live now ($((rmem/1048576)) MB) but not saved for boot; the daily engine update saves them"
else warn "network buffers small ($((rmem/1024)) KB) and not saved; the daily engine update sets and saves them"; fi
if iptables -t nat -S POSTROUTING 2>/dev/null | grep -q MASQUERADE || nft list ruleset 2>/dev/null | grep -q masquerade; then
  ok "NAT (phones' traffic out to the internet) in place"
  systemctl cat $U 2>/dev/null | grep -q 'nat' && ok "NAT is put back by the engine service at every start"
else fail "no NAT rule: phones connect but get no internet"; fi
if [ -d /var/log/journal ]; then ok "system log survives reboots"
elif [ $FIX = 1 ]; then mkdir -p /var/log/journal && systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1; systemctl restart systemd-journald; fixed "system log now kept across reboots (so an outage can be traced afterwards)"
else warn "system log is lost at every reboot"; fi
if systemctl list-timers --all --no-pager 2>/dev/null | grep -q bondtun-engine-update; then
  r=$(systemctl show bondtun-engine-update.service -p Result --value); last=$(systemctl show bondtun-engine-update.service -p ExecMainExitTimestamp --value)
  [ "$r" = success ] && ok "daily engine update last ran OK ${last:+($last)}" || warn "daily engine update result: $r ${last:+($last)}"
fi

s "The box"
up=$(cut -d. -f1 /proc/uptime); ok "up $((up/86400)) d $((up%86400/3600)) h, load $(cut -d' ' -f1-3 /proc/loadavg) on $(nproc) CPU"
memfree=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
[ "$memfree" -gt 150 ] && ok "memory free: ${memfree} MB" || warn "memory low: ${memfree} MB free"
disk=$(df --output=pcent / | tail -1 | tr -dc 0-9)
[ "$disk" -lt 85 ] && ok "disk ${disk}% used" || { [ "$disk" -lt 95 ] && warn "disk ${disk}% used" || fail "disk ${disk}% used: logs and the recorder will stop"; }
dmesg -T 2>/dev/null | grep -qiE "out of memory|oom-kill" && warn "kernel killed something for memory: $(dmesg -T | grep -iE 'oom-kill|out of memory' | tail -1)" || ok "no out-of-memory kills"
if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
  c=$(cat /proc/sys/net/netfilter/nf_conntrack_count); m=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
  [ $((c*100/m)) -lt 80 ] && ok "connection table $c of $m" || warn "connection table nearly full: $c of $m (new connections get dropped)"
fi
timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -q yes && ok "clock in sync" || warn "clock not synced (TLS and logs can go wrong)"
[ -f /var/run/reboot-required ] && warn "a system update is waiting for a reboot (pick a quiet time; everything above that says 'starts at boot' comes back)" || ok "no reboot pending"
[ -s /var/lib/bondtun-tune/needs-you.txt ] && { warn "server left a note for you:"; tail -5 /var/lib/bondtun-tune/needs-you.txt; }
grep -qsE '^\s*(cd ~/;\s*)?gemini' /root/.bashrc /root/.profile /home/*/.bashrc 2>/dev/null && warn "gemini still auto-starts at SSH login"

s "Internet and phones"
getent hosts google.com >/dev/null && ok "DNS works" || fail "DNS lookup FAILED on the server"
t=$(curl -4 -s -o /dev/null -w '%{time_total}' --max-time 8 https://www.google.com) && ok "internet from server: google in ${t}s" || fail "server can't reach the internet"
loss=$(ping -c 10 -i 0.2 -q 1.1.1.1 2>/dev/null | awk -F', ' '/packet loss/ {print $3}')
case "$loss" in 0%*) ok "ping 1.1.1.1: no loss";; "") warn "ping blocked";; *) warn "ping 1.1.1.1: $loss";; esac
if command -v bondtun-watch >/dev/null 2>&1 && systemctl is-active -q bondtun-watch; then
  ok "recorder running; last minute:"; timeout 20 bondtun-watch report --last 1m --all 2>/dev/null | tail -8 | sed 's/^/      /'
else warn "recorder (bondtun-watch) not running"; fi

printf '\n== RESULT: %s OK, %s WARN, %s FAIL, %s FIXED\n' $n_ok $n_warn $n_fail $n_fix
[ $n_fail = 0 ] && echo "Server is up and comes back by itself." || echo "Something is down: paste this back to Claude."
