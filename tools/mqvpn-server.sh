#!/bin/sh
# Installs the mqvpn multipath server next to everything else on this Linode.
# Uses UDP 10020 (Hysteria already owns UDP 443). Nothing existing is touched.
set -eu
command -v mqvpn >/dev/null 2>&1 || {
  apt-get install -y libevent-2.1-7t64 >/dev/null 2>&1 || apt-get install -y libevent-2.1-7 >/dev/null 2>&1 || true
  curl -fsSL https://github.com/mp0rta/mqvpn/releases/latest/download/install.sh -o /tmp/mqvpn-install.sh
  bash /tmp/mqvpn-install.sh --start --port 10020 --subnet 10.8.0.0/24
}
# open the port + let tunnel traffic through this server's own firewall
nft insert rule inet filter input udp dport 10020 accept 2>/dev/null || true
nft insert rule inet filter forward iifname "mqvpn0" accept 2>/dev/null || true
nft insert rule inet filter forward oifname "mqvpn0" accept 2>/dev/null || true
systemctl is-active --quiet mqvpn-server && echo "OK  mqvpn server running on UDP 10020" || { journalctl -u mqvpn-server -n 20 --no-pager; exit 1; }
echo
echo "Connection link for the iPhone app (tap it, or paste it in the app):"
mqvpn-server-info --host 104.64.96.147:10020 || mqvpn --show-link --config /etc/mqvpn/server.conf --host 104.64.96.147:10020
