#!/bin/sh
# Bondtun exit server: the mqvpn multipath engine on UDP 443, the port every
# HTTP/3 website uses, so to a carrier the tunnel is one more site (the phones
# also show a real site's name in it: profile sni). No speed cap on the server;
# each phone's profile does the regulating. The installer does not touch the
# engine's congestion control — you set that yourself.
# Run as root on your Linode (or on a fresh Ubuntu server in another region to
# add a location). Safe to run again: it puts back whatever is off.
#
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/exit-server.sh | sh
#
# At the end it prints the mqvpn:// link to paste in Bondtun (Location → Paste server link).
# PORT=... picks another port (the default is 443).
set -eu
PORT=${PORT:-443}
CONF=/etc/mqvpn/server.conf

# UDP $PORT is Bondtun's alone. Another program on it (the old sing-box, say)
# answers the phones' hello with its own certificate, and the phones refuse it.
# Stop it, and keep its service from starting again.
free_port() {
  for pid in $(ss -lunpH "sport = :$PORT" 2>/dev/null | grep -v '"mqvpn"' | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
    name=$(ps -o comm= -p "$pid" 2>/dev/null || true)
    unit=$(ps -o unit= -p "$pid" 2>/dev/null | tr -d ' ' || true)
    case "$unit" in
      *.service)
        systemctl disable --now "$unit" </dev/null >/dev/null 2>&1 || systemctl stop "$unit" </dev/null >/dev/null 2>&1 || true
        echo "Stopped $name ($unit): it held UDP $PORT." ;;
      *)
        kill "$pid" 2>/dev/null || true
        echo "Stopped $name (pid $pid): it held UDP $PORT." ;;
    esac
  done
  sleep 1
}
free_port

if ! command -v mqvpn >/dev/null 2>&1 || [ ! -f "$CONF" ]; then
  echo "Installing the mqvpn engine (server side)..."
  apt-get install -y -qq libevent-2.1-7t64 </dev/null >/dev/null 2>&1 || apt-get install -y -qq libevent-2.1-7 </dev/null >/dev/null 2>&1 || true
  curl -fsSL https://github.com/mp0rta/mqvpn/releases/latest/download/install.sh -o /tmp/mqvpn-install.sh
  # The installer asks GitHub's API which version is the latest, and the API
  # refuses an address that asked too often (cloud addresses are shared, so
  # a fresh server can be refused too); the release page can refuse them as
  # well. The latest release's checksum list names its files, version
  # included, and comes the way the installer itself just did: hand that
  # version to the installer.
  VER=$(curl -fsSL https://github.com/mp0rta/mqvpn/releases/latest/download/SHA256SUMS 2>/dev/null |
    sed -n 's|.*  mqvpn_\([0-9][0-9A-Za-z.+-]*\)_amd64\.tar\.gz$|\1|p' | head -1)
  ASK='MQVPN_VERSION=$(fetch_latest_version 3 2>/dev/null) || MQVPN_VERSION=""'
  if [ -n "$VER" ] && grep -qxF "$ASK" /tmp/mqvpn-install.sh; then
    awk -v ask="$ASK" -v ver="$VER" '$0 == ask { print "MQVPN_VERSION=" ver; next } { print }' \
      /tmp/mqvpn-install.sh >/tmp/mqvpn-install.sh.new && mv /tmp/mqvpn-install.sh.new /tmp/mqvpn-install.sh
    echo "mqvpn $VER (version from the release's file list)"
  fi
  bash /tmp/mqvpn-install.sh --start --port "$PORT" --subnet 10.8.0.0/24 </dev/null
fi

# Settings Bondtun relies on to work: the port; the per-client download
# scheduler; TCP streams (Hybrid) and the QUIC reorder buffer. Congestion
# control is left alone — the installer never writes a CC line, so set it
# yourself in [Multipath] (e.g. CC = bbr).
python3 - "$CONF" "$PORT" <<'PY'
import re, sys
path, port = sys.argv[1], sys.argv[2]
text = open(path).read()
want = {"Multipath": {"AllowClientScheduler": "true"},
        "Hybrid": {"Enabled": "true"},
        "Reorder": {"Enabled": "true"}}
lines = text.splitlines()
changed = False

def section_range(sec):
    start = next((i for i, l in enumerate(lines) if l.strip().lower() == f"[{sec.lower()}]"), None)
    if start is None:
        return None, None
    end = next((i for i in range(start + 1, len(lines)) if lines[i].strip().startswith("[")), len(lines))
    return start, end

# The port: keep the address the server listens on, change only the port.
start, end = section_range("Interface")
if start is not None:
    for i in range(start + 1, end):
        m = re.match(r"\s*Listen\s*=\s*(\S+):(\d+)\s*$", lines[i], re.I)
        if m and m.group(2) != port:
            lines[i] = f"Listen = {m.group(1)}:{port}"
            changed = True
for sec, kv in want.items():
    start, end = section_range(sec)
    if start is None:
        lines += ["", f"[{sec}]"] + [f"{k} = {v}" for k, v in kv.items()]
        changed = True
        continue
    for k, v in kv.items():
        hit = next((i for i in range(start + 1, end) if re.match(rf"\s*#?\s*{k}\s*=", lines[i], re.I)), None)
        new = f"{k} = {v}"
        if hit is None:
            at = end
            while at > start + 1 and not lines[at - 1].strip():
                at -= 1  # before the blank lines that end the section
            lines.insert(at, new); end += 1; changed = True
        elif lines[hit].strip() != new:
            lines[hit] = new; changed = True
# No IPv6 inside the tunnel: the engine refuses IPv6 unless every packet has
# room for 1280 bytes inside, so with it on the apps' smaller packet sizes
# (Safe, Small) close the tunnel. The apps keep IPv6 from leaking anyway.
for i, l in enumerate(lines):
    if re.match(r"\s*Subnet6\s*=", l, re.I):
        lines[i] = "# " + l.strip() + "   # off: Bondtun keeps IPv6 out of the tunnel"
        changed = True
if changed:
    open(path, "w").write("\n".join(lines) + "\n")
print("server.conf:", "updated" if changed else "already set")
PY

# No cap on what the server sends: a speed limit or follow-% in bondtun.conf
# (tools/server-engine.sh) goes back to off.
if [ -f /etc/mqvpn/bondtun.conf ]; then
  sed -i -E 's/^[[:space:]]*(limit-mbps|follow-percent|follow-window-ms|follow-start-mbps)[[:space:]]*=/# &/' /etc/mqvpn/bondtun.conf
fi

# Network buffers big enough that the server drops or holds back nothing: the
# kernel's defaults (208 KB a socket, 1000 packets waiting) are far below what
# several phones' lines deliver at once.
cat >/etc/sysctl.d/99-bondtun-wide-open.conf <<'EOF'
# Bondtun (tools/exit-server.sh): wide open
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 16777216
net.core.wmem_default = 16777216
net.core.netdev_max_backlog = 30000
EOF
sysctl -q -p /etc/sysctl.d/99-bondtun-wide-open.conf

# Open the port (some images ship a default-drop firewall).
nft insert rule inet filter input udp dport "$PORT" accept 2>/dev/null || true
nft insert rule inet filter forward iifname "mqvpn0" accept 2>/dev/null || true
nft insert rule inet filter forward oifname "mqvpn0" accept 2>/dev/null || true
command -v ufw >/dev/null 2>&1 && ufw allow "$PORT"/udp >/dev/null 2>&1 || true

free_port
systemctl reset-failed mqvpn-server </dev/null >/dev/null 2>&1 || true
systemctl restart mqvpn-server </dev/null
sleep 2
systemctl is-active --quiet mqvpn-server || { journalctl -u mqvpn-server -n 30 --no-pager; exit 1; }
if ! ss -lunpH "sport = :$PORT" | grep -q '"mqvpn"'; then
  echo "The engine is running but not on UDP $PORT:"
  ss -lunp "sport = :$PORT"
  exit 1
fi

# Bondtun agent: the super network (every device signed in with this server's
# link says hello and gets the list of your devices) and the app's sign-in to a
# VPN provider for country locations (Location → Sign in to a VPN provider).
# It answers only through the tunnel and only to the server key. BONDTUN_REF
# picks the branch to install from.
REF=${BONDTUN_REF:-main}
RAW="https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/$REF/tools"
LIB=/usr/local/lib/bondtun
mkdir -p "$LIB"
curl -fsSL "$RAW/bondtun-agent.py" -o "$LIB/bondtun-agent.py.new" && mv "$LIB/bondtun-agent.py.new" "$LIB/bondtun-agent.py"
curl -fsSL "$RAW/exit-locations.sh" -o "$LIB/exit-locations.sh.new" && mv "$LIB/exit-locations.sh.new" "$LIB/exit-locations.sh"
chmod 755 "$LIB/bondtun-agent.py" "$LIB/exit-locations.sh"
cat >"$LIB/agent-firewall" <<'FW'
#!/bin/sh
# The super network: your devices reach each other through the server, on the
# main link and on every country location. Their addresses (the main subnet,
# and 10.9.0.0/16 for the locations) are routed here, ahead of the rule that
# sends a location's traffic out through its country's VPN (exit-net).
MAIN=$(sed -n '/^\[Interface\]/,/^\[/ s/^[[:space:]]*Subnet[[:space:]]*=[[:space:]]*\([0-9./]*\).*/\1/p' /etc/mqvpn/server.conf | head -1)
MAIN=${MAIN:-10.8.0.0/24}
ip rule del to "$MAIN" lookup main priority 490 2>/dev/null
ip rule add to "$MAIN" lookup main priority 490
ip rule del to 10.9.0.0/16 lookup main priority 491 2>/dev/null
ip rule add to 10.9.0.0/16 lookup main priority 491
# a location that isn't running: refused here, never sent on anywhere
ip route replace unreachable 10.9.0.0/16 metric 4000
for pair in "mqvpn0 mqvpn0" "mqvpn0 btm+" "btm+ mqvpn0" "btm+ btm+"; do
  # shellcheck disable=SC2086
  set -- $pair
  iptables -C FORWARD -i "$1" -o "$2" -j ACCEPT 2>/dev/null || iptables -I FORWARD -i "$1" -o "$2" -j ACCEPT
done
# The agent's port (TCP 8765) only from the tunnels; everything else is dropped.
for dev in mqvpn0 btm+; do
  iptables -C INPUT -p tcp --dport 8765 -i "$dev" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport 8765 -i "$dev" -j ACCEPT
done
iptables -C INPUT -p tcp --dport 8765 -j DROP 2>/dev/null || iptables -A INPUT -p tcp --dport 8765 -j DROP
if nft list chain inet filter input >/dev/null 2>&1; then
  nft list chain inet filter input | grep -q 'tcp dport 8765' || {
    nft insert rule inet filter input iifname "mqvpn0" tcp dport 8765 accept
    nft insert rule inet filter input iifname "btm*" tcp dport 8765 accept
  }
fi
exit 0
FW
chmod 755 "$LIB/agent-firewall"
cat >/etc/systemd/system/bondtun-agent.service <<EOF
[Unit]
Description=Bondtun agent (the app's provider sign-in, through the tunnel only)
After=network-online.target mqvpn-server.service

[Service]
ExecStartPre=-$LIB/agent-firewall
ExecStart=/usr/bin/python3 $LIB/bondtun-agent.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable bondtun-agent >/dev/null 2>&1
systemctl restart bondtun-agent
sleep 1
if systemctl is-active --quiet bondtun-agent; then
  echo "Bondtun agent: running (the app can now sign in to a VPN provider for countries)."
else
  echo "Bondtun agent did not start:"; journalctl -u bondtun-agent -n 15 --no-pager
fi

IP=$(curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
echo
echo "OK  engine running on UDP $PORT, Copy this link and paste it in Bondtun → Location → Paste server link:"
echo
mqvpn-server-info --host "$IP:$PORT" </dev/null
