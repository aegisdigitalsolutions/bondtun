#!/bin/sh
# Downloads the newest Bondtun for Android APK from GitHub and serves it for 15
# minutes so the S26 can download it in Chrome.
#   sh ~/bondtun/tools/apk-share.sh            newest build of main
#   sh ~/bondtun/tools/apk-share.sh BRANCH     newest build of a branch
set -eu
REPO=aegisdigitalsolutions/bondtun
BRANCH=${1:-main}
D=/run/apk-share
rm -rf "$D"; mkdir -p "$D"
RUN=$(gh run list -R "$REPO" -w android-apk.yml -b "$BRANCH" -s success -L 1 --json databaseId -q '.[0].databaseId')
[ -n "$RUN" ] || { echo "No successful APK build on $BRANCH yet - check: gh run list -R $REPO -w android-apk.yml"; exit 1; }
gh run download "$RUN" -R "$REPO" -n bondtun-android-apk -D "$D"
TOK=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
mkdir -p "$D/$TOK" && mv "$D/Bondtun.apk" "$D/$TOK/" && : > "$D/index.html" && : > "$D/$TOK/index.html"
nft insert rule inet filter input tcp dport 9444 accept 2>/dev/null || true
IP=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
pkill -f "http.server 9444" 2>/dev/null || true
echo
echo "On the S26, open in Chrome (valid 15 minutes):"
echo "  http://$IP:9444/$TOK/Bondtun.apk"
echo
cd "$D" && timeout 900 python3 -m http.server 9444 >/dev/null 2>&1 &
