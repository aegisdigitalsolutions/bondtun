#!/usr/bin/env bash
# Bondtun MDM: your own Apple device management server on this Linode, for
# your iPhones and iPad.
#   NanoMDM   the MDM server (micromdm/nanomdm), API on 127.0.0.1 only
#   SCEP      gives each device its identity certificate (micromdm/scep)
#   Caddy     HTTPS for both, with a free Let's Encrypt certificate, on TCP
#             443 only: HTTP/3 stays off, since UDP 443 is Bondtun's
#   mdmutil   signs your push certificate request (micromdm/mdmutil)
#   mdm       the command you run it with (tools/mdm.py; mdm help)
#
# First point a name at this server (Linode DNS: an A record, e.g. mdm under
# faxespeed.com, to this server's IP), then, as root:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/mdm-server.sh | MDM_HOST=mdm.faxespeed.com bash
# Safe to run again (it keeps its keys, its enrollment link and your devices).
#   MDM_HOST     the name devices reach it by (required)
#   BONDTUN_REF  the branch to take mdm from (default main)
#   MDM_TLS      internal: a self-made certificate instead of Let's Encrypt (tests)
#   MDM_SKIP_DNS_CHECK=1  don't check that MDM_HOST points here (tests)
set -euo pipefail

HOST=${MDM_HOST:-}
REF=${BONDTUN_REF:-main}
RAW="https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/$REF/tools"
NANOMDM_VER=v0.9.0
SCEP_VER=v2.3.0
MDMUTIL_VER=v0.3.1
OPT=/opt/bondtun-mdm
VAR=/var/lib/bondtun-mdm
ETC=/etc/bondtun-mdm

die() { printf '%s\n' "$*" >&2; exit 1; }
say() { printf '== %s\n' "$*"; }

main() {
  [ "$(id -u)" = 0 ] || die "Run it as root."
  [ -n "$HOST" ] || die "Set MDM_HOST to the name you pointed at this server, e.g. MDM_HOST=mdm.faxespeed.com"

  if [ "${MDM_SKIP_DNS_CHECK:-0}" != 1 ]; then
    local me there
    me=$(curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || true)
    there=$(getent ahostsv4 "$HOST" | awk 'NR==1{print $1}')
    [ -n "$there" ] || die "$HOST doesn't point anywhere yet. Add its A record (Linode → Domains), wait a few minutes, run this again."
    [ -z "$me" ] || [ "$me" = "$there" ] || die "$HOST points at $there, not this server ($me). Fix its A record, wait a few minutes, run this again."
  fi

  # TCP 443 must be free for Caddy (the old sing-box held it).
  if ss -ltnpH 'sport = :443' | grep -v '"caddy"' | grep -q .; then
    ss -ltnp 'sport = :443'
    die "Something other than Caddy holds TCP 443 (above). Stop it first."
  fi

  say "Packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq </dev/null
  apt-get install -y -qq caddy unzip curl python3 openssl </dev/null >/dev/null

  say "NanoMDM $NANOMDM_VER, SCEP $SCEP_VER, mdmutil $MDMUTIL_VER"
  mkdir -p "$OPT/bin" "$VAR/www" "$VAR/scep" "$ETC"
  chmod 700 "$ETC" "$VAR/scep"
  local arch=amd64
  [ "$(uname -m)" = aarch64 ] && arch=arm64
  fetch "https://github.com/micromdm/nanomdm/releases/download/$NANOMDM_VER/nanomdm-linux-$arch-$NANOMDM_VER.zip" \
    "nanomdm-linux-$arch" "$OPT/bin/nanomdm"
  fetch "https://github.com/micromdm/scep/releases/download/$SCEP_VER/scepserver-linux-$arch-$SCEP_VER.zip" \
    "scepserver-linux-$arch" "$OPT/bin/scepserver"
  fetch "https://github.com/micromdm/mdmutil/releases/download/$MDMUTIL_VER/mdmutil-linux-$arch-$MDMUTIL_VER.zip" \
    "mdmutil-linux-$arch" "$OPT/bin/mdmutil"

  say "Keys"
  [ -s "$ETC/api.key" ] || openssl rand -hex 24 >"$ETC/api.key"
  [ -s "$ETC/scep.challenge" ] || openssl rand -hex 16 >"$ETC/scep.challenge"
  # The enrollment link carries this, so only devices you give it to enroll.
  [ -s "$ETC/enroll.token" ] || openssl rand -hex 12 >"$ETC/enroll.token"
  printf '%s\n' "$HOST" >"$ETC/host"
  chmod 600 "$ETC"/*
  if [ ! -s "$VAR/scep/depot/ca.pem" ]; then
    (cd "$VAR/scep" && "$OPT/bin/scepserver" ca -init >/dev/null)
  fi
  printf 'NANOMDM_API=%s\n' "$(cat "$ETC/api.key")" >"$ETC/nanomdm.env"
  printf 'SCEP_CHALLENGE=%s\n' "$(cat "$ETC/scep.challenge")" >"$ETC/scep.env"
  chmod 600 "$ETC/nanomdm.env" "$ETC/scep.env"
  local token
  token=$(cat "$ETC/enroll.token")

  say "Services"
  cat >/etc/systemd/system/bondtun-scep.service <<EOF
[Unit]
Description=Bondtun MDM: SCEP (device identity certificates)
After=network-online.target

[Service]
WorkingDirectory=$VAR/scep
EnvironmentFile=$ETC/scep.env
# Only Caddy (on this server) may reach it.
ExecStartPre=/bin/sh -c 'iptables -C INPUT -p tcp --dport 8080 ! -i lo -j DROP 2>/dev/null || iptables -I INPUT -p tcp --dport 8080 ! -i lo -j DROP'
# A device's identity lasts 10 years, so devices don't drop off after one.
ExecStart=$OPT/bin/scepserver -depot depot -port 8080 -allowrenew 0 -crtvalid 3650 -challenge \${SCEP_CHALLENGE}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/bondtun-nanomdm.service <<EOF
[Unit]
Description=Bondtun MDM: NanoMDM
After=network-online.target bondtun-scep.service

[Service]
EnvironmentFile=$ETC/nanomdm.env
ExecStart=$OPT/bin/nanomdm -ca $VAR/scep/depot/ca.pem -listen 127.0.0.1:9000 -storage filekv -storage-dsn $VAR/dbkv -dump
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  # mdm reads what devices say from NanoMDM's log; this keeps it, so the log
  # can rotate.
  cat >/etc/systemd/system/bondtun-mdm-refresh.service <<EOF
[Unit]
Description=Bondtun MDM: keep what your devices said (mdm refresh)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mdm refresh
EOF
  cat >/etc/systemd/system/bondtun-mdm-refresh.timer <<EOF
[Unit]
Description=Bondtun MDM: read NanoMDM's log every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
  local tls=""
  [ "${MDM_TLS:-}" = internal ] && tls="	tls internal"
  cat >/etc/caddy/Caddyfile <<EOF
# Bondtun MDM (tools/mdm-server.sh). HTTP/3 off: UDP 443 is Bondtun's.
{
	servers {
		protocols h1 h2
	}
}

$HOST {
$tls
	handle /mdm* {
		reverse_proxy 127.0.0.1:9000
	}
	handle /scep* {
		reverse_proxy 127.0.0.1:8080
	}
	handle /enroll/$token {
		root * $VAR/www
		rewrite * /enroll.mobileconfig
		header Content-Type application/x-apple-aspen-config
		file_server
	}
	handle {
		respond "Not found" 404
	}
}
EOF
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 ||
    { caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile; die "Caddy's configuration didn't check out (above)."; }
  command -v ufw >/dev/null 2>&1 && { ufw allow 80/tcp >/dev/null 2>&1 || true; ufw allow 443/tcp >/dev/null 2>&1 || true; }

  install_mdm
  systemctl daemon-reload
  for u in bondtun-scep bondtun-nanomdm caddy; do
    systemctl enable "$u" >/dev/null 2>&1
    systemctl restart "$u"
  done
  systemctl enable --now bondtun-mdm-refresh.timer >/dev/null 2>&1
  sleep 2
  for u in bondtun-scep bondtun-nanomdm caddy bondtun-mdm-refresh.timer; do
    systemctl is-active --quiet "$u" || { journalctl -u "$u" -n 20 --no-pager; die "$u didn't start (above)."; }
  done
  if ss -lunpH 'sport = :443' | grep -q '"caddy"'; then die "Caddy took UDP 443, which is Bondtun's."; fi
  [ -s "$ETC/topic" ] && mdm profile >/dev/null

  echo
  echo "OK  Your MDM server runs at https://$HOST"
  if [ -s "$ETC/topic" ]; then
    echo "Enroll a device: open https://$HOST/enroll/$token in Safari on it."
  else
    echo "Next: Apple's push certificate. Start with: mdm csr YOUR-EMAIL"
  fi
}

# fetch URL NAME-IN-ZIP DEST: one binary out of a release zip.
fetch() {
  local tmp
  tmp=$(mktemp -d)
  curl -fsSL "$1" -o "$tmp/r.zip" || die "Couldn't download $1"
  unzip -q -o "$tmp/r.zip" -d "$tmp"
  local found
  found=$(find "$tmp" -type f -name "$2*" | head -1)
  [ -n "$found" ] || die "No $2 in $1"
  install -m 755 "$found" "$3"
  rm -rf "$tmp"
}

# mdm, the command (tools/mdm.py from the same branch as this script).
install_mdm() {
  local tmp
  tmp=$(mktemp)
  curl -fsSL "$RAW/mdm.py" -o "$tmp" || die "Couldn't download $RAW/mdm.py"
  python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$tmp" ||
    die "$RAW/mdm.py came down broken; run this again."
  install -m 755 "$tmp" /usr/local/bin/mdm
  rm -f "$tmp"
}

# Everything above is read before any of it runs, so a cut-off download does
# nothing.
main "$@"
