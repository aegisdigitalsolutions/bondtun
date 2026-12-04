#!/bin/sh
# Updates the bond server on the Linode to this repo's latest code.
# Run on the server as root:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/update-server.sh | sh
# Keeps your existing key and settings (bondtun.service is not touched).
set -eu
REPO=https://github.com/aegisdigitalsolutions/bondtun
DIR=/opt/bondtun-src

if ! command -v go >/dev/null 2>&1 && [ ! -x /usr/local/go/bin/go ]; then
  echo "Installing Go..."
  V=$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -n1)
  curl -fsSL "https://go.dev/dl/$V.linux-amd64.tar.gz" | tar -C /usr/local -xz
fi
export PATH="$PATH:/usr/local/go/bin"

if [ -d "$DIR/.git" ]; then
  git -C "$DIR" fetch -q --depth 1 origin main && git -C "$DIR" reset -q --hard origin/main
else
  git clone -q --depth 1 "$REPO" "$DIR"
fi

cd "$DIR"
go build -o /tmp/bond-server.new ./cmd/bond-server
install -m 755 /tmp/bond-server.new /usr/local/bin/bond-server
systemctl restart bondtun
sleep 1
systemctl is-active --quiet bondtun && echo "OK  bond server updated and running ($(git rev-parse --short HEAD))" \
  || { journalctl -u bondtun -n 30 --no-pager; exit 1; }
