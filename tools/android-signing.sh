#!/usr/bin/env bash
# Makes a new signing key for the Android app and stores it as GitHub secrets
# (ANDROID_KEYSTORE_B64, ANDROID_KEYSTORE_PASSWORD), which the APK workflow
# signs with. Run it once, on the server (needs gh logged in and openssl):
#
#   sh ~/bondtun/tools/android-signing.sh
#
# The key and its password are kept in ~/signing/ (readable by you only). Copy
# them somewhere safe off the server too: an APK signed with a different key
# can't update the installed app, so losing the key means uninstalling the app
# (and its settings) again. Never commit them.
#
# It won't replace a key that is already there; to make a new one on purpose,
# move ~/signing/bondtun-android.p12 away first.
set -eu
R=aegisdigitalsolutions/bondtun
S=~/signing
KS=$S/bondtun-android.p12
PW=$S/bondtun-android.password

command -v openssl > /dev/null || { echo "needs openssl"; exit 1; }
command -v gh > /dev/null || { echo "needs gh (logged in)"; exit 1; }

mkdir -p $S
chmod 700 $S
umask 077

if [ -f $KS ]; then
  echo "Using the key already in $KS"
  [ -f $PW ] || { echo "missing $PW (the key's password)"; exit 1; }
else
  openssl rand -base64 33 | tr -d '\n/+=' > $PW
  T=$(mktemp -d)
  trap 'rm -rf "$T"' EXIT
  # 30 years: Android wants a key that outlives the app.
  openssl req -x509 -newkey rsa:4096 -sha256 -days 10950 -nodes \
    -keyout "$T/key.pem" -out "$T/cert.pem" -subj "/CN=Bondtun/O=Faxe" 2> /dev/null
  openssl pkcs12 -export -name bondtun -inkey "$T/key.pem" -in "$T/cert.pem" \
    -out $KS -passout file:$PW
  echo "New key: $KS (password in $PW)"
fi

echo "Fingerprint (SHA-256):"
openssl pkcs12 -in $KS -passin file:$PW -nokeys 2> /dev/null \
  | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2

base64 -w0 $KS | gh secret set ANDROID_KEYSTORE_B64 -R $R
gh secret set ANDROID_KEYSTORE_PASSWORD -R $R < $PW
echo "Secrets set. Next APK build is signed with this key."
echo "On the S26: uninstall Bondtun once, then install the new APK."
