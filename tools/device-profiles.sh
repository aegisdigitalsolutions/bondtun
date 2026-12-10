#!/usr/bin/env bash
# Bondtun device profiles: what you install on your iPhones, iPad and S26
# besides the apps. Run as root on your server:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/device-profiles.sh | DOMAIN=faxespeed.com bash
# It asks for your home Wi-Fi's name and password (Enter skips the Wi-Fi
# profile), then writes to /root/bondtun-profiles:
#   Bondtun-CA.mobileconfig     iPhone/iPad: your own certificate authority
#   bondtun-ca.crt              S26: the same CA as an Android certificate
#   Encrypted-DNS.mobileconfig  iPhone/iPad: DNS over HTTPS (Cloudflare)
#   Home-WiFi.mobileconfig      iPhone/iPad: your home Wi-Fi, auto-join, fixed address
# Take them off with Termius (SFTP, /root/bondtun-profiles) and open each on
# the device; SETUP.md "Device profiles" says where to install them. With
# the MDM set up (tools/mdm-server.sh): mdm install all FILE pushes one.
#
# The CA's key never leaves this server (/etc/bondtun/ca/ca.key, root only),
# and the CA can only vouch for DOMAIN (and names under it) and the tunnel's
# addresses (10.8.0.0/16, 10.9.0.0/16): even if the key leaked, nobody could
# use it to pass off another site, like your bank, to your devices. Without
# DOMAIN it vouches for tunnel addresses only. A second run keeps the CA.
#   DOMAIN                  your domain, e.g. faxespeed.com
#   WIFI_SSID / WIFI_PASS   the home Wi-Fi, instead of being asked
#   BONDTUN_PROFILES_DIR    where the files go (default /root/bondtun-profiles)
#   BONDTUN_CA_DIR          where the CA lives (default /etc/bondtun/ca)
#   BONDTUN_NONINTERACTIVE=1  never ask (tests)
set -euo pipefail

CA_DIR=${BONDTUN_CA_DIR:-/etc/bondtun/ca}
OUT=${BONDTUN_PROFILES_DIR:-/root/bondtun-profiles}
DOMAIN=${DOMAIN:-}
SSID=${WIFI_SSID:-}
PASS=${WIFI_PASS:-}
DOH_URL=https://cloudflare-dns.com/dns-query
DOH_ADDRS="1.1.1.1 1.0.0.1 2606:4700:4700::1111 2606:4700:4700::1001"

die() { printf '%s\n' "$*" >&2; exit 1; }
uuid() { tr 'a-z' 'A-Z' </proc/sys/kernel/random/uuid; }
# text inside an XML element
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"; }

command -v openssl >/dev/null || die "openssl is missing (apt-get install openssl)."
case "$DOMAIN" in
  ""|*[!A-Za-z0-9.-]*|.*|*.) [ -z "$DOMAIN" ] || die "DOMAIN looks wrong: $DOMAIN" ;;
esac

# --- the CA ---
umask 077
mkdir -p "$CA_DIR"
if [ ! -s "$CA_DIR/ca.key" ] || [ ! -s "$CA_DIR/ca.crt" ]; then
  # Only DOMAIN and the tunnel's addresses. Without DOMAIN a DNS name that
  # can't exist is the only one allowed: with no DNS entry at all, every
  # name would be.
  dns=${DOMAIN:-bondtun.invalid}
  cat >"$CA_DIR/ca.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = Bondtun Root CA (${DOMAIN:-tunnel only})
O = Bondtun
[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
nameConstraints = critical, permitted;DNS:$dns, permitted;IP:10.8.0.0/255.255.0.0, permitted;IP:10.9.0.0/255.255.0.0
EOF
  openssl ecparam -name prime256v1 -genkey -noout -out "$CA_DIR/ca.key"
  openssl req -x509 -new -key "$CA_DIR/ca.key" -days 3650 -sha256 -config "$CA_DIR/ca.cnf" -out "$CA_DIR/ca.crt"
  chmod 600 "$CA_DIR/ca.key"
  echo "Made your CA: $CA_DIR/ca.crt (key stays here, root only)"
else
  echo "Your CA is already here: $CA_DIR/ca.crt (kept)"
fi
umask 022

mkdir -p "$OUT"
chmod 700 "$OUT"

# --- iPhone/iPad profiles ---
# profile FILE NAME ID DESCRIPTION PAYLOAD-DICT-BODY
profile() {
  cat >"$OUT/$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadContent</key>
  <array>
    <dict>
$5
      <key>PayloadDisplayName</key><string>$(xml "$2")</string>
      <key>PayloadIdentifier</key><string>com.faxe.bondtun.$3.payload</string>
      <key>PayloadUUID</key><string>$(uuid)</string>
      <key>PayloadVersion</key><integer>1</integer>
    </dict>
  </array>
  <key>PayloadDescription</key><string>$(xml "$4")</string>
  <key>PayloadDisplayName</key><string>$(xml "$2")</string>
  <key>PayloadIdentifier</key><string>com.faxe.bondtun.$3</string>
  <key>PayloadOrganization</key><string>Bondtun</string>
  <key>PayloadRemovalDisallowed</key><false/>
  <key>PayloadType</key><string>Configuration</string>
  <key>PayloadUUID</key><string>$(uuid)</string>
  <key>PayloadVersion</key><integer>1</integer>
</dict>
</plist>
EOF
}

der=$(openssl x509 -in "$CA_DIR/ca.crt" -outform der | base64 -w 0)
profile Bondtun-CA.mobileconfig "Bondtun Root CA" ca \
  "Your own certificate authority. It can only vouch for ${DOMAIN:-no domain} and your tunnel's addresses." \
"      <key>PayloadType</key><string>com.apple.security.root</string>
      <key>PayloadCertificateFileName</key><string>bondtun-ca.cer</string>
      <key>PayloadContent</key><data>$der</data>"

addrs=""
for a in $DOH_ADDRS; do addrs="$addrs<string>$a</string>"; done
profile Encrypted-DNS.mobileconfig "Encrypted DNS (Cloudflare)" dns \
  "Name lookups over HTTPS whenever Bondtun isn't carrying them: before the tunnel is up, for apps that skip it, and on its fallback." \
"      <key>PayloadType</key><string>com.apple.dnsSettings.managed</string>
      <key>DNSSettings</key>
      <dict>
        <key>DNSProtocol</key><string>HTTPS</string>
        <key>ServerURL</key><string>$DOH_URL</string>
        <key>ServerAddresses</key><array>$addrs</array>
      </dict>"

cp "$CA_DIR/ca.crt" "$OUT/bondtun-ca.crt"

# --- home Wi-Fi ---
if [ -z "$SSID" ] && [ "${BONDTUN_NONINTERACTIVE:-0}" != 1 ] && [ -r /dev/tty ]; then
  printf 'Home Wi-Fi name (Enter to skip the Wi-Fi profile): ' >/dev/tty
  IFS= read -r SSID </dev/tty || SSID=""
  if [ -n "$SSID" ]; then
    printf 'Its password (not shown): ' >/dev/tty
    stty -echo </dev/tty 2>/dev/null || true
    IFS= read -r PASS </dev/tty || PASS=""
    stty echo </dev/tty 2>/dev/null || true
    printf '\n' >/dev/tty
  fi
fi
rm -f "$OUT/Home-WiFi.mobileconfig"
if [ -n "$SSID" ]; then
  if [ -n "$PASS" ]; then
    sec="      <key>EncryptionType</key><string>Any</string>
      <key>Password</key><string>$(xml "$PASS")</string>"
  else
    sec="      <key>EncryptionType</key><string>None</string>"
  fi
  profile Home-WiFi.mobileconfig "Home Wi-Fi: $SSID" wifi \
    "Joins your home Wi-Fi on its own, with one fixed address, so the line-sharing link between your devices stays put." \
"      <key>PayloadType</key><string>com.apple.wifi.managed</string>
      <key>SSID_STR</key><string>$(xml "$SSID")</string>
      <key>HIDDEN_NETWORK</key><false/>
      <key>AutoJoin</key><true/>
      <key>IsHotspot</key><false/>
      <key>DisableAssociationMACRandomization</key><true/>
$sec"
  chmod 600 "$OUT/Home-WiFi.mobileconfig"
fi

echo
echo "Ready in $OUT:"
ls -1 "$OUT"
