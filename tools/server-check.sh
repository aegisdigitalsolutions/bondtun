#!/bin/bash
# Bondtun server health check. Read-only: it changes nothing.
# Run as root:  bash server-check.sh 2>&1 | tee /root/bondtun-check.txt
s() { printf '\n===== %s\n' "$*"; }

s "Box"
uptime; free -m | head -2; df -h / | tail -1
nproc; cat /proc/loadavg

s "Main server (mqvpn-server)"
systemctl is-active mqvpn-server
systemctl show mqvpn-server -p ActiveEnterTimestamp -p NRestarts -p MainPID
journalctl -u mqvpn-server --since "-6h" --no-pager | grep -ciE "error|fail|drop|timeout|abort|segfault" | sed 's/^/error-ish lines in last 6h: /'
journalctl -u mqvpn-server --since "-6h" --no-pager | grep -iE "error|fail|abort|segfault|restart" | tail -25
journalctl -u mqvpn-server --no-pager | grep bondtun.conf | tail -6

s "Engine on the server"
/usr/local/bin/mqvpn --version 2>&1 | head -2
ls -l --time-style=long-iso /usr/local/bin/mqvpn
[ -f /var/lib/bondtun/stock-engine/.saved ] && echo "Bondtun engine swapped in (stock kept)" || echo "No stock-engine backup: server may be on the STOCK release"
if [ -f /opt/bondtun-engine/patches.log ]; then
  echo "Patches built in: $(grep -c '^engine-patches:' /opt/bondtun-engine/patches.log)"
  grep -i "borrowed" /opt/bondtun-engine/patches.log && echo ">>> PATCH 12 (borrowed lines only add) IS IN THE RUNNING BUILD" || echo "No patch 12"
  ls -l --time-style=long-iso /opt/bondtun-engine/patches.log
fi

s "Server sending settings (uncommented lines only)"
grep -vE '^\s*(#|$)' /etc/mqvpn/bondtun.conf 2>/dev/null || echo "(none set)"
grep -vE '^\s*(#|$)' /etc/mqvpn/server.conf | grep -viE 'key|psk|token|secret|password|cert'

s "Other Bondtun services"
systemctl list-units --all --no-pager 'bondtun*' 'mqvpn*' | head -30
journalctl -u 'bondtun-exit@*' --since "-6h" --no-pager | grep -iE "error|fail|restart|inactivity|TLS|AUTH" | tail -15

s "Network"
ip -br link | grep -E "mqvpn|btm|tun"
ip -br addr | grep -E "mqvpn|btm|tun"
sysctl net.ipv4.ip_forward net.core.rmem_max net.ipv4.tcp_congestion_control
cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null
iptables -t mangle -S | grep -i mss
iptables -t nat -S POSTROUTING
nft list ruleset 2>/dev/null | grep -nE "policy drop|mqvpn|btm" | head
ss -s | head -3
dmesg -T 2>/dev/null | grep -iE "oom|conntrack|dropping|out of memory|segfault" | tail -10

s "DNS and the internet, from the server itself"
cat /etc/resolv.conf | grep -v '^#'
getent hosts apple.com google.com || echo "DNS LOOKUP FAILED"
curl -s -o /dev/null -w "google: %{http_code} in %{time_total}s\n" --max-time 10 https://www.google.com
ping -c 5 -q 1.1.1.1 | tail -2
ping -c 3 -M do -s 1472 -q 1.1.1.1 | tail -2

s "Repo checkout on the server"
git -C ~/bondtun branch --show-current 2>/dev/null; git -C ~/bondtun log --oneline -1 2>/dev/null
echo; echo "Done. Paste everything above back to Claude."
