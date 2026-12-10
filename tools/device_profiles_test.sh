#!/usr/bin/env bash
# Tests for tools/device-profiles.sh, run in a scratch folder (CI runs it;
# locally: bash tools/device_profiles_test.sh). Needs openssl and python3.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

run() {
  BONDTUN_CA_DIR="$T/ca" BONDTUN_PROFILES_DIR="$T/out" BONDTUN_NONINTERACTIVE=1 \
    DOMAIN="example.net" WIFI_SSID='Home & "5G" <x>' WIFI_PASS="p<ss>&'w" \
    bash "$HERE/device-profiles.sh" >"$T/run.log" 2>&1 || { cat "$T/run.log"; fail "the script failed"; }
}
run

# the CA: key private to root, a CA certificate limited to the domain and the tunnel
[ "$(stat -c %a "$T/ca/ca.key")" = 600 ] || fail "ca.key is not 600"
openssl x509 -in "$T/ca/ca.crt" -noout -text >"$T/ca.txt"
grep -q "CA:TRUE" "$T/ca.txt" || fail "not a CA"
grep -q "Name Constraints" "$T/ca.txt" || fail "no name constraints"
grep -q "DNS:example.net" "$T/ca.txt" || fail "domain not permitted"
grep -q "IP:10.8.0.0/255.255.0.0" "$T/ca.txt" || fail "tunnel range not permitted"

# what it signs: the domain and the tunnel's addresses yes, anyone else's name no
leaf() {  # name san
  openssl ecparam -name prime256v1 -genkey -noout -out "$T/$1.key" 2>/dev/null
  openssl req -new -key "$T/$1.key" -subj "/CN=$1" -out "$T/$1.csr" 2>/dev/null
  printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\n' "$2" >"$T/$1.ext"
  openssl x509 -req -in "$T/$1.csr" -CA "$T/ca/ca.crt" -CAkey "$T/ca/ca.key" -CAcreateserial \
    -days 30 -extfile "$T/$1.ext" -out "$T/$1.crt" 2>/dev/null
}
leaf ok "DNS:dns.example.net,IP:10.8.0.1"
openssl verify -CAfile "$T/ca/ca.crt" "$T/ok.crt" >/dev/null 2>&1 || fail "its own domain and 10.8.0.1 don't verify"
leaf bank "DNS:www.bank.com"
if openssl verify -CAfile "$T/ca/ca.crt" "$T/bank.crt" >/dev/null 2>&1; then
  fail "it can vouch for someone else's name"
fi
leaf ip "IP:8.8.8.8"
if openssl verify -CAfile "$T/ca/ca.crt" "$T/ip.crt" >/dev/null 2>&1; then
  fail "it can vouch for an address outside the tunnel"
fi

# the files to install
for f in bondtun-ca.crt Bondtun-CA.mobileconfig Encrypted-DNS.mobileconfig Home-WiFi.mobileconfig; do
  [ -s "$T/out/$f" ] || fail "$f missing"
done
cmp -s <(openssl x509 -in "$T/out/bondtun-ca.crt" -outform der) <(openssl x509 -in "$T/ca/ca.crt" -outform der) ||
  fail "the Android certificate isn't the CA"

python3 - "$T" <<'PY' || fail "profile contents"
import plistlib, subprocess, sys
T = sys.argv[1]
def load(name):
    with open(f"{T}/out/{name}", "rb") as f:
        p = plistlib.load(f)
    assert p["PayloadType"] == "Configuration", name
    assert len(p["PayloadContent"]) == 1, name
    for k in ("PayloadIdentifier", "PayloadUUID", "PayloadDisplayName"):
        assert p[k] and p["PayloadContent"][0][k], (name, k)
    assert p["PayloadUUID"] != p["PayloadContent"][0]["PayloadUUID"], name
    return p["PayloadContent"][0]
ca = load("Bondtun-CA.mobileconfig")
assert ca["PayloadType"] == "com.apple.security.root"
der = subprocess.run(["openssl", "x509", "-in", f"{T}/ca/ca.crt", "-outform", "der"],
                     capture_output=True, check=True).stdout
assert ca["PayloadContent"] == der, "the profile's certificate isn't the CA"
dns = load("Encrypted-DNS.mobileconfig")
assert dns["PayloadType"] == "com.apple.dnsSettings.managed"
assert dns["DNSSettings"]["DNSProtocol"] == "HTTPS"
assert dns["DNSSettings"]["ServerURL"].startswith("https://")
wifi = load("Home-WiFi.mobileconfig")
assert wifi["PayloadType"] == "com.apple.wifi.managed"
assert wifi["SSID_STR"] == 'Home & "5G" <x>', wifi["SSID_STR"]
assert wifi["Password"] == "p<ss>&'w", wifi["Password"]
assert wifi["AutoJoin"] is True and wifi["DisableAssociationMACRandomization"] is True
PY

# run again: the same CA (devices that trust it keep trusting it)
before=$(openssl x509 -in "$T/ca/ca.crt" -noout -fingerprint -sha256)
run
[ "$before" = "$(openssl x509 -in "$T/ca/ca.crt" -noout -fingerprint -sha256)" ] || fail "a second run made a new CA"

# no Wi-Fi given: no Wi-Fi profile, the rest as before
rm -rf "$T/out"
BONDTUN_CA_DIR="$T/ca" BONDTUN_PROFILES_DIR="$T/out" BONDTUN_NONINTERACTIVE=1 \
  bash "$HERE/device-profiles.sh" >"$T/run2.log" 2>&1 || { cat "$T/run2.log"; fail "no-Wi-Fi run failed"; }
[ ! -e "$T/out/Home-WiFi.mobileconfig" ] || fail "a Wi-Fi profile without a network"
[ -s "$T/out/Encrypted-DNS.mobileconfig" ] || fail "no DNS profile on the second run"

# no domain: the CA still can't vouch for any outside name
rm -rf "$T/ca2"
BONDTUN_CA_DIR="$T/ca2" BONDTUN_PROFILES_DIR="$T/out2" BONDTUN_NONINTERACTIVE=1 \
  bash "$HERE/device-profiles.sh" >"$T/run3.log" 2>&1 || { cat "$T/run3.log"; fail "no-domain run failed"; }
openssl x509 -in "$T/ca2/ca.crt" -noout -text | grep -q "DNS:" || fail "no DNS constraint without a domain (any name would pass)"

echo "device-profiles tests: all passed"
