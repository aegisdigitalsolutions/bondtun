#!/usr/bin/env bash
# Bondtun MDM: your own Apple device management server on this Linode, for
# your iPhones and iPad.
#   NanoMDM   the MDM server (micromdm/nanomdm), API on 127.0.0.1 only
#   SCEP      gives each device its identity certificate (micromdm/scep)
#   Caddy     HTTPS for both, with a free Let's Encrypt certificate, on TCP
#             443 only: HTTP/3 stays off, since UDP 443 is Bondtun's
#   mdm       the command you run it with (mdm help)
#
# First point a name at this server (Linode DNS: an A record, e.g. mdm under
# faxespeed.com, to this server's IP), then, as root:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/mdm-server.sh | MDM_HOST=mdm.faxespeed.com bash
# Safe to run again (it keeps its keys and your devices).
#   MDM_HOST   the name devices reach it by (required)
#   MDM_TLS    internal: a self-made certificate instead of Let's Encrypt (tests)
#   MDM_SKIP_DNS_CHECK=1  don't check that MDM_HOST points here (tests)
set -euo pipefail

HOST=${MDM_HOST:-}
NANOMDM_VER=v0.9.0
SCEP_VER=v2.3.0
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

  say "NanoMDM $NANOMDM_VER and SCEP $SCEP_VER"
  mkdir -p "$OPT/bin" "$VAR/www" "$VAR/scep" "$ETC"
  chmod 700 "$ETC" "$VAR/scep"
  local arch=amd64
  [ "$(uname -m)" = aarch64 ] && arch=arm64
  fetch "https://github.com/micromdm/nanomdm/releases/download/$NANOMDM_VER/nanomdm-linux-$arch-$NANOMDM_VER.zip" \
    "nanomdm-linux-$arch" "$OPT/bin/nanomdm"
  fetch "https://github.com/micromdm/scep/releases/download/$SCEP_VER/scepserver-linux-$arch-$SCEP_VER.zip" \
    "scepserver-linux-$arch" "$OPT/bin/scepserver"

  say "Keys"
  [ -s "$ETC/api.key" ] || openssl rand -hex 24 >"$ETC/api.key"
  [ -s "$ETC/scep.challenge" ] || openssl rand -hex 16 >"$ETC/scep.challenge"
  printf '%s\n' "$HOST" >"$ETC/host"
  chmod 600 "$ETC"/*
  if [ ! -s "$VAR/scep/depot/ca.pem" ]; then
    (cd "$VAR/scep" && "$OPT/bin/scepserver" ca -init >/dev/null)
  fi
  printf 'NANOMDM_API=%s\n' "$(cat "$ETC/api.key")" >"$ETC/nanomdm.env"
  printf 'SCEP_CHALLENGE=%s\n' "$(cat "$ETC/scep.challenge")" >"$ETC/scep.env"
  chmod 600 "$ETC/nanomdm.env" "$ETC/scep.env"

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
ExecStart=$OPT/bin/scepserver -depot depot -port 8080 -allowrenew 0 -challenge \${SCEP_CHALLENGE}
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
	handle /enroll {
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

  install_mdm_command
  systemctl daemon-reload
  for u in bondtun-scep bondtun-nanomdm caddy; do
    systemctl enable "$u" >/dev/null 2>&1
    systemctl restart "$u"
  done
  sleep 2
  for u in bondtun-scep bondtun-nanomdm caddy; do
    systemctl is-active --quiet "$u" || { journalctl -u "$u" -n 20 --no-pager; die "$u didn't start (above)."; }
  done
  if ss -lunpH 'sport = :443' | grep -q '"caddy"'; then die "Caddy took UDP 443, which is Bondtun's."; fi
  [ -s "$ETC/topic" ] && mdm profile >/dev/null

  echo
  echo "OK  Your MDM server runs at https://$HOST"
  if [ -s "$ETC/topic" ]; then
    echo "Enroll a device: open https://$HOST/enroll in Safari on it."
  else
    echo "Next: the Apple push certificate. When you have it here as push.pem and push.key:"
    echo "  mdm pushcert push.pem push.key"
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

install_mdm_command() {
  cat >/usr/local/bin/mdm <<'MDM'
#!/usr/bin/env bash
# Bondtun MDM (tools/mdm-server.sh): send your devices commands.
set -euo pipefail
ETC=/etc/bondtun-mdm
VAR=/var/lib/bondtun-mdm
API=http://127.0.0.1:9000
KEY=$(cat "$ETC/api.key")
HOST=$(cat "$ETC/host")

usage() {
  cat <<'H'
mdm pushcert PUSH.pem PUSH.key   upload Apple's push certificate; makes the enrollment profile
mdm profile                      make the enrollment profile again (https://HOST/enroll)
mdm devices                      your enrolled devices
mdm push ID|all                  wake a device so it picks up waiting commands
mdm info ID|all                  name, model, iOS, phone number, carrier, roaming, battery
mdm apps ID|all                  the apps installed
mdm lock ID                      lock the screen
mdm manage ID BUNDLE-ID          take management of an app you installed (the device asks first)
mdm send ID|all RequestType [Key=Value ...]   any MDM command
mdm results [N]                  the last N answers from your devices (default 20)
ID is a device's enrollment ID from mdm devices.
H
}

# What the devices said (NanoMDM -dump writes every request to its log).
said() { journalctl -u bondtun-nanomdm --no-pager -o cat 2>/dev/null || true; }

devices_json() {
  said >"$VAR/said.txt"
  python3 - "$VAR/said.txt" <<'PY'
import json, plistlib, re, sys
text = open(sys.argv[1]).read()
seen = {}
for block in re.findall(r"<\?xml.*?</plist>", text, re.S):
    try:
        p = plistlib.loads(block.encode())
    except Exception:
        continue
    udid = p.get("UDID") or p.get("EnrollmentID")
    if not udid:
        continue
    d = seen.setdefault(udid, {"id": udid})
    mt = p.get("MessageType")
    if mt == "Authenticate":
        d.update({k: p[k] for k in ("DeviceName", "Model", "OSVersion", "ProductName") if k in p})
    if mt == "CheckOut":
        d["removed"] = True
    if mt in ("Authenticate", "TokenUpdate"):
        d.pop("removed", None)
    q = p.get("QueryResponses")
    if isinstance(q, dict):
        d.update({k: q[k] for k in ("DeviceName", "Model", "OSVersion", "ProductName", "PhoneNumber") if k in q})
print(json.dumps([d for d in seen.values() if not d.get("removed")]))
PY
}

targets() {
  if [ "$1" = all ]; then
    devices_json >"$VAR/devices.json"
    python3 -c 'import json,sys; print(",".join(d["id"] for d in json.load(open(sys.argv[1]))))' "$VAR/devices.json"
  else
    printf '%s\n' "$1"
  fi
}

# command RequestType [Key=Value ...]: the command plist
command_plist() {
  python3 - "$@" <<'PY'
import plistlib, sys, uuid
cmd = {"RequestType": sys.argv[1]}
for kv in sys.argv[2:]:
    k, _, v = kv.partition("=")
    if v in ("true", "false"):
        v = v == "true"
    elif v.lstrip("-").isdigit():
        v = int(v)
    elif "," in v:
        v = [x for x in v.split(",") if x]
    cmd[k] = v
sys.stdout.buffer.write(plistlib.dumps({"Command": cmd, "CommandUUID": str(uuid.uuid4())}))
PY
}

enqueue() { # targets, then command args
  local ids=$1; shift
  [ -n "$ids" ] || { echo "No devices enrolled yet."; exit 1; }
  command_plist "$@" | curl -fsS -T - -u "nanomdm:$KEY" "$API/v1/enqueue/$ids"
  echo
}

case "${1:-help}" in
  pushcert)
    [ $# -eq 3 ] || { usage; exit 2; }
    out=$(cat "$2" "$3" | curl -fsS -T - -u "nanomdm:$KEY" "$API/v1/pushcert")
    topic=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["topic"])')
    printf '%s\n' "$topic" >"$ETC/topic"
    echo "Push certificate in. Topic: $topic"
    exec "$0" profile
    ;;
  profile)
    [ -s "$ETC/topic" ] || { echo "Upload the push certificate first: mdm pushcert PUSH.pem PUSH.key"; exit 1; }
    python3 - "$HOST" "$(cat "$ETC/topic")" "$(cat "$ETC/scep.challenge")" "$VAR/www/enroll.mobileconfig" <<'PY'
import plistlib, sys, uuid
host, topic, challenge, path = sys.argv[1:5]
scep_uuid = str(uuid.uuid5(uuid.NAMESPACE_DNS, host + "/scep")).upper()
profile = {
    "PayloadContent": [
        {
            "PayloadContent": {"Key Type": "RSA", "Challenge": challenge, "Key Usage": 5, "Keysize": 2048,
                               "URL": f"https://{host}/scep", "Subject": [[["CN", "Bondtun MDM device"]]]},
            "PayloadIdentifier": "com.faxe.bondtun.mdm.scep",
            "PayloadType": "com.apple.security.scep",
            "PayloadUUID": scep_uuid,
            "PayloadVersion": 1,
        },
        {
            "AccessRights": 8191,
            "CheckOutWhenRemoved": True,
            "IdentityCertificateUUID": scep_uuid,
            "PayloadIdentifier": "com.faxe.bondtun.mdm.mdm",
            "PayloadType": "com.apple.mdm",
            "PayloadUUID": str(uuid.uuid5(uuid.NAMESPACE_DNS, host + "/mdm")).upper(),
            "PayloadVersion": 1,
            "ServerCapabilities": ["com.apple.mdm.per-user-connections", "com.apple.mdm.bootstraptoken",
                                   "com.apple.mdm.token"],
            "ServerURL": f"https://{host}/mdm",
            "SignMessage": True,
            "Topic": topic,
        },
    ],
    "PayloadDisplayName": "Bondtun MDM",
    "PayloadDescription": "Lets your own server manage this device.",
    "PayloadIdentifier": "com.faxe.bondtun.mdm",
    "PayloadType": "Configuration",
    "PayloadUUID": str(uuid.uuid5(uuid.NAMESPACE_DNS, host)).upper(),
    "PayloadVersion": 1,
}
with open(path, "wb") as f:
    plistlib.dump(profile, f)
PY
    echo "Enrollment profile ready: open https://$HOST/enroll in Safari on each device."
    ;;
  devices)
    devices_json >"$VAR/devices.json"
    python3 - "$VAR/devices.json" <<'PY'
import json, sys
ds = json.load(open(sys.argv[1]))
if not ds:
    print("No devices enrolled yet. Open the /enroll link in Safari on a device.")
for d in ds:
    extra = " ".join(str(d[k]) for k in ("DeviceName", "ProductName", "OSVersion", "PhoneNumber") if k in d)
    print(d["id"], extra)
PY
    ;;
  push)
    [ $# -eq 2 ] || { usage; exit 2; }
    curl -fsS -u "nanomdm:$KEY" "$API/v1/push/$(targets "$2")"; echo ;;
  info)
    [ $# -eq 2 ] || { usage; exit 2; }
    enqueue "$(targets "$2")" DeviceInformation \
      Queries=DeviceName,Model,ProductName,OSVersion,PhoneNumber,CurrentCarrierNetwork,SubscriberCarrierNetwork,IsRoaming,BatteryLevel,ICCID,IMEI,WiFiMAC,IsSupervised
    echo "Answers come back in a few seconds: mdm results" ;;
  apps)
    [ $# -eq 2 ] || { usage; exit 2; }
    enqueue "$(targets "$2")" InstalledApplicationList
    echo "Answers come back in a few seconds: mdm results" ;;
  lock)
    [ $# -eq 2 ] || { usage; exit 2; }
    enqueue "$2" DeviceLock ;;
  manage)
    [ $# -eq 3 ] || { usage; exit 2; }
    enqueue "$2" InstallApplication Identifier="$3" ChangeManagementState=Managed InstallAsManaged=true ManagementFlags=1 ;;
  send)
    [ $# -ge 3 ] || { usage; exit 2; }
    ids=$(targets "$2"); shift 2
    enqueue "$ids" "$@" ;;
  results)
    said >"$VAR/said.txt"
    python3 - "$VAR/said.txt" "${2:-20}" <<'PY'
import plistlib, re, sys
text, n = open(sys.argv[1]).read(), int(sys.argv[2])
out = []
for block in re.findall(r"<\?xml.*?</plist>", text, re.S):
    try:
        p = plistlib.loads(block.encode())
    except Exception:
        continue
    if "CommandUUID" in p and "Status" in p:
        who, status, cmd = p.get("UDID", "?"), p["Status"], p["CommandUUID"]
        body = {k: v for k, v in p.items() if k not in ("UDID", "CommandUUID", "Status", "EnrollmentID")}
        out.append(f"{who} {status} {cmd}\n  {body}")
print("\n".join(out[-n:]) or "Nothing yet.")
PY
    ;;
  help|-h|--help) usage ;;
  *) usage; exit 2 ;;
esac
MDM
  chmod 755 /usr/local/bin/mdm
}

# Everything above is read before any of it runs, so a cut-off download does
# nothing.
main "$@"
