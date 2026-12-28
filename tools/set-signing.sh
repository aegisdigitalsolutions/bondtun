#!/usr/bin/env bash
# Loads your certificate + profiles from ~/signing into GitHub secrets, then asks for Apple ID + app-specific password.
set -eu
R=aegisdigitalsolutions/bondtun
S=~/signing
[ -f $S/bondtun.p12 ] || { echo "missing $S/bondtun.p12"; exit 1; }
[ -f $S/app.mobileprovision ] || { echo "missing $S/app.mobileprovision (rename your com.faxe.bonding profile to this)"; exit 1; }
[ -f $S/tunnel.mobileprovision ] || { echo "missing $S/tunnel.mobileprovision (rename your com.faxe.bonding.tunnel profile to this)"; exit 1; }
for f in app tunnel; do
  echo "$f profile: $(openssl smime -inform der -verify -noverify -in $S/$f.mobileprovision 2>/dev/null | grep -A1 '<key>Name</key>' | tail -1 | sed 's/<[^>]*>//g;s/^[ \t]*//')"
done
base64 -w0 $S/bondtun.p12 | gh secret set P12_B64 -R $R
gh secret set P12_PASSWORD -R $R -b "bondtun"
base64 -w0 $S/app.mobileprovision | gh secret set PROFILE_APP_B64 -R $R
base64 -w0 $S/tunnel.mobileprovision | gh secret set PROFILE_TUNNEL_B64 -R $R
# optional: the Home Screen widget's profile (App ID com.faxe.bonding.widget, with Network Extensions)
if [ -f $S/widget.mobileprovision ]; then base64 -w0 $S/widget.mobileprovision | gh secret set PROFILE_WIDGET_B64 -R $R; fi
read -rp "Apple ID email: " AID
gh secret set APPLE_ID -R $R -b "$AID"
echo "Now paste your app-specific password (xxxx-xxxx-xxxx-xxxx) when asked:"
gh secret set APP_SPECIFIC_PASSWORD -R $R
echo; gh secret list -R $R
