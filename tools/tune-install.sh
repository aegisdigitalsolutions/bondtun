#!/bin/sh
# Installs bondtun-tune on the exit server: it tunes the server's sending per
# device and hour of day, fixes what breaks (engine down or hung, recorder
# stuck, disk full, settings drifting), and keeps itself, the recorder and
# the engine current from GitHub. Installs the recorder too if it's missing.
# Run as root, once; safe to run again. After this nothing needs running.
#
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/tune-install.sh | sh
#
# Then, any time:  bondtun-tune status
set -eu
RAW=${RAW:-https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools}
HERE=$(dirname "$0")

[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }

if ! systemctl is-active --quiet bondtun-watch; then
  echo "Installing the recorder first."
  if [ -f "$HERE/watch-install.sh" ]; then sh "$HERE/watch-install.sh"; else curl -fsSL "$RAW/watch-install.sh" | sh; fi
fi

if [ -f "$HERE/bondtun-tune.py" ]; then
  install -m 755 "$HERE/bondtun-tune.py" /usr/local/bin/bondtun-tune
else
  curl -fsSL "$RAW/bondtun-tune.py" -o /usr/local/bin/bondtun-tune
  chmod 755 /usr/local/bin/bondtun-tune
fi

cat >/etc/systemd/system/bondtun-tune.service <<'EOF'
[Unit]
Description=Bondtun tune: tunes the server per device and hour, fixes what breaks, keeps itself current
After=mqvpn-server.service bondtun-watch.service

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/bondtun-tune run
Restart=always
RestartSec=10
Nice=5

[Install]
WantedBy=multi-user.target
EOF

# What it couldn't fix, shown when you log in (Termius included).
cat >/etc/profile.d/bondtun-needs-you.sh <<'EOF'
if [ -s /var/lib/bondtun-tune/needs-you.txt ]; then
  echo "Bondtun needs you (bondtun-tune status for more):"
  sed 's/^/  /' /var/lib/bondtun-tune/needs-you.txt
fi
EOF

systemctl daemon-reload
systemctl enable bondtun-tune >/dev/null 2>&1
systemctl restart bondtun-tune
sleep 5
if systemctl is-active --quiet bondtun-tune; then
  echo "bondtun-tune is running. It watches for 3 days, then tunes by itself. Nothing else to run."
  bondtun-tune status | head -8
else
  echo "bondtun-tune did not start:"; journalctl -u bondtun-tune -n 20 --no-pager
fi
