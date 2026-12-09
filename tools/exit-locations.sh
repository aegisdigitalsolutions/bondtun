#!/usr/bin/env bash
# Bondtun locations: other countries, through your own server.
#
# Your phones keep bonding to this server (the short hop, where the lines are
# lossy). The server then carries their traffic on through a VPN provider's
# server in the country you pick (the long hop, datacenter to datacenter), so
# sites see that country. Each country gets its own port here, and the apps
# list each one as a location.
#
# 1. Get OpenVPN files from a VPN provider that gives you an OpenVPN username
#    and password for them (Proton VPN Free does: account.protonvpn.com →
#    Downloads → OpenVPN configuration files, and Account → OpenVPN username).
#    Put the .ovpn files (or the .zip) in /root/exits on this server.
#    Termius: SFTP, open /root, make a folder "exits", upload into it.
# 2. Run as root (after tools/exit-server.sh):
#      curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/exit-locations.sh | bash
#    It asks for the provider's OpenVPN username and password once, here on
#    the server. They are kept in /etc/bondtun/exits/login (root only).
# 3. Copy the block of mqvpn:// links it prints. In Bondtun: Location →
#    Paste server link (iPhone) or Add from links (S26). All of them at once.
#
# The Bondtun app can do steps 1-3 for you: Location → Sign in to a VPN
# provider sends the files and login through the tunnel to bondtun-agent,
# which runs this script (BONDTUN_NONINTERACTIVE=1) and adds the locations.
#
# A country's VPN starts when a phone connects to that location and stops 5
# minutes after the last one leaves. Free plans allow one connection, so by
# default only one country runs at a time: picking another stops an idle one
# first (MAX_ACTIVE=3 allows three, for paid plans). ALWAYS_ON=1 keeps every
# country connected. TOR=1 also adds a provider's Tor configs. RELOGIN=1 asks
# for the login again. Safe to run again, for example after adding files.
set -euo pipefail

SRC=${SRC:-/root/exits}
DIR=/etc/bondtun/exits
LIB=/usr/local/lib/bondtun
MAIN=/etc/mqvpn/server.conf
BASEPORT=${BASEPORT:-10020}
TOR=${TOR:-0}
ALWAYS_ON=${ALWAYS_ON:-0}
MAX_ACTIVE=${MAX_ACTIVE:-$(cat /etc/bondtun/exits/max-active 2>/dev/null || echo 1)}
NONINTERACTIVE=${BONDTUN_NONINTERACTIVE:-0}

[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ -f "$MAIN" ] || { echo "No $MAIN: run tools/exit-server.sh first."; exit 1; }
MQVPN=$(command -v mqvpn) || { echo "mqvpn is not installed: run tools/exit-server.sh first."; exit 1; }

shopt -s nullglob nocaseglob
mkdir -p "$SRC"
if [ -z "$(find "$SRC" -maxdepth 2 \( -iname '*.ovpn' -o -iname '*.zip' \) -print -quit)" ]; then
  echo "No OpenVPN files in $SRC."
  echo "Upload your provider's .ovpn files (or the .zip they came in) there, then run this again."
  exit 1
fi

echo "Installing OpenVPN..."
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq openvpn unzip </dev/null >/dev/null 2>&1 \
  || { apt-get update -qq </dev/null >/dev/null && apt-get install -y -qq openvpn unzip </dev/null >/dev/null; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for z in "$SRC"/*.zip; do unzip -o -q "$z" -d "$WORK"; done
find "$SRC" -maxdepth 2 -iname '*.ovpn' -exec cp {} "$WORK"/ \;

mkdir -p "$DIR" "$LIB"
chmod 700 "$DIR"

# The provider login, asked once (from the terminal, not the piped script).
# From the app (non-interactive) bondtun-agent has already written it.
if [ "$NONINTERACTIVE" = 1 ] && [ ! -s "$DIR/login" ]; then
  echo "No provider login was saved."; exit 1
fi
if [ "$NONINTERACTIVE" != 1 ] && { [ ! -s "$DIR/login" ] || [ "${RELOGIN:-0}" = 1 ]; }; then
  if [ ! -r /dev/tty ]; then echo "Run this from a terminal: it has to ask for the provider login."; exit 1; fi
  printf "VPN provider OpenVPN username: " >/dev/tty; read -r VUSER </dev/tty
  printf "VPN provider OpenVPN password: " >/dev/tty; stty -echo </dev/tty; read -r VPASS </dev/tty; stty echo </dev/tty; echo >/dev/tty
  umask 077
  printf '%s\n%s\n' "$VUSER" "$VPASS" >"$DIR/login"
  umask 022
fi
chmod 600 "$DIR/login"

# ---- helpers the services use -------------------------------------------

cat >"$LIB/exit-net" <<'SH'
#!/bin/sh
# exit-net setup|teardown N: routing for Bondtun location N.
# Traffic from the location's tunnel subnet leaves only through that country's
# VPN; while that VPN is down it is refused, never sent from this server.
act=$1; i=$2
T=$((200 + i)); NET="10.9.$i.0/24"; DEV="btx$i"; TUN="btm$i"
if [ "$act" = setup ]; then
  sysctl -qw net.ipv4.ip_forward=1
  ip rule del to "$NET" lookup main 2>/dev/null
  ip rule del from "$NET" lookup "$T" 2>/dev/null
  # replies to the phones (and anything else addressed to them) stay here
  ip rule add to "$NET" lookup main priority $((500 + i))
  ip rule add from "$NET" lookup "$T" priority $((1000 + i))
  ip route replace unreachable default metric 4000 table "$T"
  iptables -t nat -C POSTROUTING -s "$NET" -o "$DEV" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$NET" -o "$DEV" -j MASQUERADE
  iptables -C FORWARD -i "$TUN" -o "$DEV" -j ACCEPT 2>/dev/null || iptables -I FORWARD -i "$TUN" -o "$DEV" -j ACCEPT
  iptables -C FORWARD -i "$DEV" -o "$TUN" -j ACCEPT 2>/dev/null || iptables -I FORWARD -i "$DEV" -o "$TUN" -j ACCEPT
  # the country's VPN adds its own headers: keep TCP segments small enough
  iptables -t mangle -C FORWARD -o "$DEV" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
    || iptables -t mangle -A FORWARD -o "$DEV" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  if nft list chain inet filter forward >/dev/null 2>&1; then
    nft list chain inet filter forward | grep -q "iifname \"$TUN\"" || nft insert rule inet filter forward iifname "$TUN" accept
    nft list chain inet filter forward | grep -q "oifname \"$TUN\"" || nft insert rule inet filter forward oifname "$TUN" accept
  fi
else
  ip rule del to "$NET" lookup main 2>/dev/null
  ip rule del from "$NET" lookup "$T" 2>/dev/null
  ip route flush table "$T" 2>/dev/null
  iptables -t nat -D POSTROUTING -s "$NET" -o "$DEV" -j MASQUERADE 2>/dev/null
  iptables -D FORWARD -i "$TUN" -o "$DEV" -j ACCEPT 2>/dev/null
  iptables -D FORWARD -i "$DEV" -o "$TUN" -j ACCEPT 2>/dev/null
  iptables -t mangle -D FORWARD -o "$DEV" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
fi
exit 0
SH

cat >"$LIB/exit-route" <<'SH'
#!/bin/sh
# OpenVPN up/down hook: the country's VPN becomes location N's way out.
# Called as: exit-route up|down TABLE, then OpenVPN's own arguments (dev first).
act=$1; T=$2; d=${3:-${dev:-}}
[ -n "$d" ] || exit 0
if [ "$act" = up ]; then
  sysctl -qw "net.ipv4.conf.$d.rp_filter=2" 2>/dev/null
  ip route replace default dev "$d" table "$T" metric 10
else
  ip route del default dev "$d" table "$T" 2>/dev/null
fi
exit 0
SH

cat >"$LIB/exit-watch.py" <<'PY'
#!/usr/bin/env python3
# Starts a location's country VPN while phones use it and stops it 5 minutes
# after the last one leaves. When a country is needed and MAX_ACTIVE countries
# already run, an idle one is stopped first (free plans allow one connection).
# Phones per location come from each entry server's control API (loopback).
import json, os, socket, subprocess, time

DIR = "/etc/bondtun/exits"
IDLE = 300
STEP = 3

def clients(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=2) as s:
            s.sendall(b'{"cmd":"get_stats"}\n')
            buf = b""
            while not buf.endswith(b"\n"):
                chunk = s.recv(4096)
                if not chunk:
                    break
                buf += chunk
        return int(json.loads(buf.decode() or "{}").get("n_clients", 0))
    except Exception:
        return 0

def active(i):
    return subprocess.run(["systemctl", "is-active", "--quiet", f"bondtun-exit@{i}"]).returncode == 0

def setting(name, default):
    try:
        return int(open(os.path.join(DIR, name)).read().strip())
    except Exception:
        return default

idle = {}
while True:
    try:
        locs = json.load(open(os.path.join(DIR, "locations.json")))
    except Exception:
        locs = []
    always = os.path.exists(os.path.join(DIR, "always-on"))
    cap = max(1, setting("max-active", 1))
    use = {l["index"]: always or clients(l["control"]) > 0 for l in locs}
    running = {i for i in use if active(i)}
    for i, wanted in use.items():
        if wanted:
            idle[i] = 0
        elif i in running:
            idle[i] = idle.get(i, 0) + STEP
            if idle[i] >= IDLE and not always:
                subprocess.run(["systemctl", "stop", f"bondtun-exit@{i}"])
                running.discard(i)
    for i, wanted in use.items():
        if not wanted or i in running:
            continue
        # make room: stop the longest-idle country that nobody is using
        while not always and len(running) >= cap:
            spare = sorted((j for j in running if not use.get(j)), key=lambda j: -idle.get(j, 0))
            if not spare:
                break
            subprocess.run(["systemctl", "stop", f"bondtun-exit@{spare[0]}"])
            running.discard(spare[0])
        subprocess.run(["systemctl", "start", f"bondtun-exit@{i}"])
        running.add(i)
    time.sleep(STEP)
PY
chmod 755 "$LIB/exit-net" "$LIB/exit-route" "$LIB/exit-watch.py"

# ---- configs ---------------------------------------------------------------

cat >"$LIB/exit-configs.py" <<'PY'
#!/usr/bin/env python3
# Turns a VPN provider's .ovpn files into one Bondtun location per country:
# an entry server config (this server, its own port) and an exit config (the
# provider's server, carrying only that location's traffic).
#   exit-configs.py WORKDIR OUTDIR MAIN_CONF BASEPORT TOR(0|1)
import glob, json, os, re, shutil, sys

work, out, main, baseport, tor = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5] == "1"

CC = {
    "ae": "UAE", "ar": "Argentina", "at": "Austria", "au": "Australia", "be": "Belgium",
    "bg": "Bulgaria", "br": "Brazil", "ca": "Canada", "ch": "Switzerland", "cl": "Chile",
    "co": "Colombia", "cy": "Cyprus", "cz": "Czechia", "de": "Germany", "dk": "Denmark",
    "ee": "Estonia", "es": "Spain", "fi": "Finland", "fr": "France", "gb": "United Kingdom",
    "gr": "Greece", "hk": "Hong Kong", "hr": "Croatia", "hu": "Hungary", "id": "Indonesia",
    "ie": "Ireland", "il": "Israel", "in": "India", "is": "Iceland", "it": "Italy",
    "jp": "Japan", "kr": "South Korea", "lt": "Lithuania", "lu": "Luxembourg", "lv": "Latvia",
    "md": "Moldova", "mx": "Mexico", "my": "Malaysia", "nl": "Netherlands", "no": "Norway",
    "nz": "New Zealand", "ph": "Philippines", "pl": "Poland", "pt": "Portugal", "ro": "Romania",
    "rs": "Serbia", "se": "Sweden", "sg": "Singapore", "si": "Slovenia", "sk": "Slovakia",
    "th": "Thailand", "tr": "Turkey", "tw": "Taiwan", "ua": "Ukraine", "uk": "United Kingdom",
    "us": "United States", "vn": "Vietnam", "za": "South Africa",
}
NAME_CC = {v.lower(): k for k, v in CC.items() if k != "uk"}
NAME_CC.update({"usa": "us", "czech republic": "cz", "united states of america": "us",
                "great britain": "gb", "england": "gb", "korea": "kr", "holland": "nl"})
NOISE = {"udp", "tcp", "tor", "free", "protonvpn", "proton", "net", "com", "ovpn", "openvpn",
         "config", "vpn", "server", "secure", "core", "plus", "node", "p2p", "tcp443", "udp1194"}

def flag(cc):
    cc = "gb" if cc == "uk" else cc
    return "".join(chr(0x1F1E6 + ord(ch) - ord("a")) for ch in cc)

def describe(path, text):
    """(name, flag, proto, is_tor) for one provider file."""
    base = os.path.splitext(os.path.basename(path))[0]
    tokens = [t for t in re.split(r"[\s_.\-]+", base) if t]
    low = [t.lower() for t in tokens]
    is_tor = "tor" in low
    proto = "tcp" if "tcp" in low else "udp" if "udp" in low else None
    if proto is None:
        m = re.search(r"^\s*proto\s+(tcp|udp)", text, re.M | re.I) \
            or re.search(r"^\s*remote\s+\S+\s+\d+\s+(tcp|udp)", text, re.M | re.I)
        proto = m.group(1).lower() if m else "udp"
    words = [t for t in tokens if t.lower() not in NOISE and not re.fullmatch(r"\d+[a-z]?", t.lower())]
    cc = None
    if words and words[0].lower() in CC:          # nl-free-05, us-ny-01, ...
        cc = words[0].lower()
    elif any(len(w) == 2 and w.lower() in CC for w in words):
        cc = next(w.lower() for w in words if len(w) == 2 and w.lower() in CC)
    if cc and (len(words[0]) == 2 or not NAME_CC.get(" ".join(words).lower())):
        name = CC[cc]
    else:
        name = " ".join(w if (w.isupper() and len(w) <= 3) else w.capitalize() for w in words) or base
        cc = NAME_CC.get(name.lower())
    return name, (flag(cc) if cc else "🌐"), proto, is_tor

# Lines the location setup replaces, and options for other platforms.
# Lines the location setup replaces, options for other platforms, and every
# option that could run a program or read other files on this server.
DROP = re.compile(r"^\s*(redirect-gateway|dhcp-option|dev|dev-type|auth-user-pass|route-nopull|"
                  r"script-security|up|down|down-pre|route-up|route-pre-down|route|route-ipv6|ifconfig-ipv6|"
                  r"block-outside-dns|pull-filter|user|group|daemon|log|log-append|ncp-ciphers|"
                  r"data-ciphers|data-ciphers-fallback|auth-nocache|status|management|"
                  r"register-dns|dhcp-renew|dhcp-release|ip-win32|route-method|route-delay|"
                  r"plugin|ipchange|iproute|setenv|setenv-safe|cd|chroot|config|writepid|tls-verify|"
                  r"tls-export-cert|client-connect|client-disconnect|learn-address|auth-user-pass-verify|"
                  r"tls-crypt-v2-verify|askpass|auth-gen-token-secret|persist-tun)\b", re.I)

def provider_lines(text):
    """The provider's config without what we replace; inline blocks
    (<ca> ... </ca>) are copied untouched."""
    out, block = [], None
    for l in text.splitlines():
        if block:
            out.append(l)
            if re.match(rf"^\s*</{re.escape(block)}>\s*$", l):
                block = None
            continue
        m = re.match(r"^\s*<([A-Za-z][\w-]*)>\s*$", l)
        if m:
            block = m.group(1)
            out.append(l)
            continue
        if not DROP.match(l):
            out.append(l)
    return out

# Pick one file per country: UDP over TCP (faster), Tor only when asked.
best = {}
for path in sorted(glob.glob(os.path.join(work, "**", "*.ovpn"), recursive=True)):
    text = open(path, encoding="utf-8", errors="replace").read()
    if not re.search(r"^\s*remote\s+\S+", text, re.M):
        continue
    name, flg, proto, is_tor = describe(path, text)
    if is_tor:
        if not tor:
            continue
        name, flg = f"Tor ({name})", "🧅"
    rank = 2 if proto == "udp" else 1
    if name not in best or rank > best[name][1]:
        best[name] = (path, rank, flg, text)

names = sorted(best, key=lambda n: (n.startswith("Tor"), n == "Global", n.lower()))[:30]
if not names:
    sys.exit("No usable .ovpn files found (each needs a 'remote' line).")

main_lines = open(main).read().splitlines()

def entry_conf(i, port):
    """This server's own config as location i's entry: its own port, subnet,
    tunnel and control port; no IPv6; no TCP lane (it would leave from this
    server, not the country)."""
    want = {
        "interface": {"Listen": f"0.0.0.0:{port}", "Subnet": f"10.9.{i}.0/24", "TunName": f"btm{i}"},
        "hybrid": {"Enabled": "false"},
        "control": {"Listen": f"127.0.0.1:{9200 + i}"},
    }
    lines, section, seen = [], None, {}
    for l in main_lines:
        m = re.match(r"\s*\[(\w+)\]", l)
        if m:
            section = m.group(1).lower()
            seen.setdefault(section, set())
            lines.append(l)
            continue
        kv = re.match(r"\s*([A-Za-z0-9_]+)\s*=\s*(.*)$", l)
        if kv and section:
            k, v = kv.group(1), kv.group(2).strip()
            if section == "interface" and k.lower() == "subnet6":
                continue
            if section == "auth" and k.lower() == "user" and v.count(":") >= 2:
                l = f"User = {':'.join(v.split(':')[:2])}"   # fixed addresses belong to the main subnet
            for wk, wv in want.get(section, {}).items():
                if wk.lower() == k.lower():
                    l = f"{wk} = {wv}"
                    seen[section].add(wk.lower())
        lines.append(l)
    for sec, kv in want.items():
        missing = [(k, v) for k, v in kv.items() if k.lower() not in seen.get(sec, set())]
        if not missing:
            continue
        if sec in seen:
            idx = next(n for n, l in enumerate(lines) if re.match(rf"\s*\[{sec}\]", l, re.I))
            end = next((n for n in range(idx + 1, len(lines)) if lines[n].strip().startswith("[")), len(lines))
            for k, v in missing:
                lines.insert(end, f"{k} = {v}")
                end += 1
        else:
            lines += ["", f"[{sec.capitalize()}]"] + [f"{k} = {v}" for k, v in missing]
    return "\n".join(lines) + "\n"

locs = []
for n, name in enumerate(names, start=1):
    path, _, flg, text = best[name]
    port = baseport + n
    d = os.path.join(out, str(n))
    os.makedirs(d, exist_ok=True)
    keep = provider_lines(text) + [
        "",
        "# --- Bondtun: this VPN carries one location's traffic, nothing else ---",
        f"dev btx{n}",
        "dev-type tun",
        f"auth-user-pass {out}/login",
        "auth-nocache",
        "route-nopull",
        'pull-filter ignore "redirect-gateway"',
        'pull-filter ignore "route-ipv6"',
        'pull-filter ignore "ifconfig-ipv6"',
        "data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305:AES-256-CBC",
        "data-ciphers-fallback AES-256-CBC",
        "script-security 2",
        f'up "/usr/local/lib/bondtun/exit-route up {200 + n}"',
        f'down "/usr/local/lib/bondtun/exit-route down {200 + n}"',
        "connect-retry 2 10",
        "verb 3",
    ]
    for fname, body in (("exit.ovpn", "\n".join(keep) + "\n"), ("server.conf", entry_conf(n, port))):
        p = os.path.join(d, fname)
        with open(p, "w") as f:
            f.write(body)
        os.chmod(p, 0o600)
    locs.append({"index": n, "name": name, "flag": flg, "port": port, "control": 9200 + n,
                 "source": os.path.basename(path)})

# drop locations left over from an earlier, longer run
for extra in glob.glob(os.path.join(out, "[0-9]*")):
    k = os.path.basename(extra)
    if os.path.isdir(extra) and k.isdigit() and int(k) > len(locs):
        os.system(f"systemctl disable --now bondtun-entry@{k} bondtun-exit@{k} >/dev/null 2>&1")
        shutil.rmtree(extra, ignore_errors=True)

with open(os.path.join(out, "locations.json"), "w") as f:
    json.dump(locs, f, ensure_ascii=False, indent=1)
print(f"{len(locs)} locations: " + ", ".join(f"{l['flag']} {l['name']} ({l['source']})" for l in locs))
PY
chmod 755 "$LIB/exit-configs.py"
python3 "$LIB/exit-configs.py" "$WORK" "$DIR" "$MAIN" "$BASEPORT" "$TOR"

# ---- services --------------------------------------------------------------

cat >/etc/systemd/system/bondtun-entry@.service <<EOF
[Unit]
Description=Bondtun location %i (entry on this server)
After=network-online.target mqvpn-server.service
Wants=network-online.target

[Service]
ExecStartPre=$LIB/exit-net setup %i
ExecStart=$MQVPN --config $DIR/%i/server.conf
ExecStopPost=$LIB/exit-net teardown %i
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/bondtun-exit@.service <<EOF
[Unit]
Description=Bondtun location %i (country VPN)
After=network-online.target bondtun-entry@%i.service

[Service]
WorkingDirectory=$DIR/%i
ExecStart=$(command -v openvpn) --config $DIR/%i/exit.ovpn
Restart=on-failure
RestartSec=5
EOF

cat >/etc/systemd/system/bondtun-exits.service <<EOF
[Unit]
Description=Bondtun locations (runs a country's VPN while a phone uses it)
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 $LIB/exit-watch.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

if [ "$ALWAYS_ON" = 1 ]; then touch "$DIR/always-on"; else rm -f "$DIR/always-on"; fi
echo "$MAX_ACTIVE" >"$DIR/max-active"

# loose reverse-path filtering, so replies coming back through a country's VPN are accepted
if [ "$(sysctl -n net.ipv4.conf.all.rp_filter)" = 1 ]; then sysctl -qw net.ipv4.conf.all.rp_filter=2; fi
sysctl -qw net.ipv4.ip_forward=1
printf 'net.ipv4.ip_forward = 1\nnet.ipv4.conf.all.rp_filter = 2\n' >/etc/sysctl.d/90-bondtun-locations.conf

systemctl daemon-reload
COUNT=$(python3 -c "import json;print(len(json.load(open('$DIR/locations.json'))))")
for i in $(seq 1 "$COUNT"); do
  PORT=$((BASEPORT + i))
  nft insert rule inet filter input udp dport "$PORT" accept 2>/dev/null || true
  if command -v ufw >/dev/null 2>&1; then ufw allow "$PORT"/udp >/dev/null 2>&1 || true; fi
  systemctl enable bondtun-entry@"$i" >/dev/null 2>&1
  systemctl restart bondtun-entry@"$i"
  if systemctl is-active --quiet bondtun-exit@"$i"; then systemctl restart bondtun-exit@"$i"; fi
done
systemctl enable bondtun-exits >/dev/null 2>&1
systemctl restart bondtun-exits

# From the app: bondtun-agent reads locations.json itself.
if [ "$NONINTERACTIVE" = 1 ]; then
  sleep 2
  for i in $(seq 1 "$COUNT"); do
    systemctl is-active --quiet bondtun-entry@"$i" || { echo "Location $i did not start:"; journalctl -u bondtun-entry@"$i" -n 5 --no-pager; exit 1; }
  done
  echo "$COUNT locations ready."
  exit 0
fi

# ---- the links -------------------------------------------------------------

IP=$(curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
# The main server's own port (443 since tools/exit-server.sh moved it there).
MAINPORT=$(sed -n '/^\[Interface\]/,/^\[/ s/^[[:space:]]*Listen[[:space:]]*=.*:\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$MAIN" | head -1)
MAINPORT=${MAINPORT:-443}
LINK=$(mqvpn-server-info --host "$IP:$MAINPORT" </dev/null 2>/dev/null | grep -o 'mqvpn://[^[:space:]]*' | head -1)
[ -n "$LINK" ] || { echo "Could not read the server link (mqvpn-server-info)."; exit 1; }

sleep 2
echo
for i in $(seq 1 "$COUNT"); do
  systemctl is-active --quiet bondtun-entry@"$i" || { echo "Location $i did not start:"; journalctl -u bondtun-entry@"$i" -n 15 --no-pager; }
done

python3 - "$LINK" "$IP" "$MAINPORT" "$DIR/locations.json" <<'PY'
import json, sys
from urllib.parse import quote
link, ip, mainport, path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
query = link.split("?", 1)[1] if "?" in link else ""
locs = json.load(open(path))
print("Locations:", ", ".join(f"{l['flag']} {l['name']}" for l in locs))
print()
print("Copy everything between the lines, then in Bondtun: Location → Paste server link (iPhone)")
print("or Add from links (S26):")
print("-" * 60)
print(f"mqvpn://{ip}:{mainport}?{query}&name={quote('Miami (direct)')}&flag={quote('🇺🇸')}")
for l in locs:
    print(f"mqvpn://{ip}:{l['port']}?{query}&name={quote(l['name'])}&flag={quote(l['flag'])}&relay=1")
print("-" * 60)
print()
print("A country connects a few seconds after you pick it. To see one connect:")
print("  journalctl -u 'bondtun-exit@*' -n 30 --no-pager")
PY
