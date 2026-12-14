#!/bin/sh
# Installs bondtun-watch on the exit server: an always-on recorder of every
# line's speed, delay, queue and loss, reconnects, CPU, steal and drops, every
# 10 s, kept 10 days (about 10 MB a day). Run as root; safe to run again.
#
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/watch-install.sh | sh
#
# Then, when it was slow:   bondtun-watch report
#                           bondtun-watch report --at 14:35
#
# It needs the engine's control API, which listens on 127.0.0.1 only. If it
# is off, this turns it on and restarts the engine once: phones reconnect by
# themselves within a few seconds.
set -eu
CONF=/etc/mqvpn/server.conf
SRC=${SRC:-https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/bondtun-watch.py}

[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ -f "$CONF" ] || { echo "No $CONF: run exit-server.sh first."; exit 1; }

changed=$(python3 - "$CONF" <<'PY'
import re, sys
path = sys.argv[1]
lines = open(path).read().splitlines()
sec = None
for l in lines:
    s = l.strip()
    if s.startswith("["):
        sec = s.lower()
    elif sec == "[control]" and re.match(r"listen\s*=", s, re.I):
        print("no"); sys.exit()
# The installer's commented-out pair, or nothing: write a live one.
for i, l in enumerate(lines):
    if l.strip() == "# [Control]" and i + 1 < len(lines) and re.match(r"#\s*Listen\s*=", lines[i + 1].strip()):
        lines[i], lines[i + 1] = "[Control]", "Listen = 127.0.0.1:9090"
        break
else:
    lines += ["", "[Control]", "Listen = 127.0.0.1:9090"]
open(path, "w").write("\n".join(lines) + "\n")
print("yes")
PY
)
if [ "$changed" = yes ]; then
  echo "Turned on the engine's control API (127.0.0.1:9090). Restarting the engine: phones reconnect in a few seconds."
  systemctl restart mqvpn-server
  sleep 2
fi

if [ -f "$(dirname "$0")/bondtun-watch.py" ]; then
  install -m 755 "$(dirname "$0")/bondtun-watch.py" /usr/local/bin/bondtun-watch
else
  curl -fsSL "$SRC" -o /usr/local/bin/bondtun-watch
  chmod 755 /usr/local/bin/bondtun-watch
fi

cat >/etc/systemd/system/bondtun-watch.service <<EOF
[Unit]
Description=Bondtun watch: records line speed, delay, loss and server health every 10 s
After=mqvpn-server.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/bondtun-watch run
Restart=always
RestartSec=5
Nice=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable bondtun-watch >/dev/null 2>&1
systemctl restart bondtun-watch
sleep 25
if systemctl is-active --quiet bondtun-watch; then
  echo "bondtun-watch is recording. Next time it's slow, note the time and run:  bondtun-watch report --at HH:MM"
  bondtun-watch report --last 1m --all | tail -15
else
  echo "bondtun-watch did not start:"; journalctl -u bondtun-watch -n 20 --no-pager
fi
