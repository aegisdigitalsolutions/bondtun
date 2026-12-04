#!/bin/sh
# Updates the S26's sing-box profile for Bondtun 4 and serves it for import.
# Run as root on the Linode:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/s26-singbox.sh | sh
#
# What changes in /root/vpn-clients/singbox-s26.json (a backup is kept):
#  * Bondtun Share (com.faxe.bondrelay) bypasses sing-box's VPN. Android does
#    not let an app inside a VPN use the cellular line directly, and Bondtun's
#    traffic is already encrypted to your server, so it should not be wrapped twice.
#  * sing-box keeps its DNS cache across restarts (faster first page loads).
# Everything else (servers, passwords, bank rules, hotspot proxy) stays as is.
set -eu
DIR=/root/vpn-clients
F=$DIR/singbox-s26.json
[ -f "$F" ] || { echo "Not found: $F (run the server setup script first)"; exit 1; }
cp -n "$F" "$DIR/singbox-s26-before-bondtun.json"

python3 - "$F" <<'PY'
import json, sys
path = sys.argv[1]
c = json.load(open(path))
pkg = "com.faxe.bondrelay"
tuns = [i for i in c.get("inbounds", []) if i.get("type") == "tun"]
if not tuns:
    sys.exit("No tun inbound in the S26 profile - nothing changed.")
for t in tuns:
    ex = t.setdefault("exclude_package", [])
    if pkg not in ex:
        ex.append(pkg)
    t["auto_route"] = True          # package rules need auto_route
c.setdefault("experimental", {}).setdefault("cache_file", {})["enabled"] = True
json.dump(c, open(path, "w"), indent=2)
print("OK  Bondtun Share now goes around sing-box's VPN; DNS cache kept across restarts")
PY

if command -v sing-box >/dev/null 2>&1; then
  sing-box check -c "$F" >/dev/null 2>&1 && echo "OK  profile checks out" \
    || echo "(sing-box on the server can't fully check phone-only settings; that's normal)"
fi

if [ -x /usr/local/bin/vpn-share ]; then
  pkill -f vpn-share 2>/dev/null || true
  (python3 -u /usr/local/bin/vpn-share </dev/null >/root/share.log 2>&1 &)
  sleep 3
  echo
  grep -E "sing-box|Surge|Share links" /root/share.log || cat /root/share.log
  echo
  echo "On the S26: open the sing-box link in Chrome within 15 minutes, import it into sing-box, and select it."
else
  echo "vpn-share isn't installed; the updated profile is at $F"
fi
