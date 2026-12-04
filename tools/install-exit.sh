#!/bin/sh
# Turns a fresh Ubuntu server (e.g. a $5 Linode in another region) into a
# Bondtun exit / location. Run as root:
#   curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/install-exit.sh | sh -s -- tokyo
# At the end it prints the line to paste under [Exit] in the app's Config.
set -eu
NAME=${1:-exit}
PORT=4443
REPO=https://github.com/aegisdigitalsolutions/bondtun
DIR=/opt/bondtun-src

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git nftables >/dev/null
if ! command -v go >/dev/null 2>&1; then
  apt-get install -y -qq golang-1.22-go >/dev/null 2>&1 && ln -sf /usr/lib/go-1.22/bin/go /usr/local/bin/go \
    || apt-get install -y -qq golang-go >/dev/null
fi

if [ -d "$DIR/.git" ]; then
  git -C "$DIR" fetch -q --depth 1 origin main && git -C "$DIR" reset -q --hard origin/main
else
  git clone -q --depth 1 "$REPO" "$DIR"
fi
cd "$DIR" && go build -o /usr/local/bin/bond-server ./cmd/bond-server

mkdir -p /root/vpn-clients
[ -s /etc/bondtun.key ] || head -c 24 /dev/urandom | base64 | tr -d '/+=' > /etc/bondtun.key
chmod 600 /etc/bondtun.key
KEY=$(cat /etc/bondtun.key)

cat > /etc/systemd/system/bondtun.service <<UNIT
[Unit]
Description=Bondtun bond server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/bin/sh -c 'exec /usr/local/bin/bond-server -listen :$PORT -psk "\$\$(cat /etc/bondtun.key)"'
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

# forward + NAT the tunnel out of the main interface
echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/90-bondtun.conf
sysctl -q -p /etc/sysctl.d/90-bondtun.conf
WAN=$(ip -4 route show default | awk '{print $5; exit}')
cat > /etc/nftables.d-bondtun.conf <<NFT
table ip bondtun_nat {
  chain post { type nat hook postrouting priority 100; oifname "$WAN" ip saddr 10.77.0.0/24 masquerade; }
}
table inet bondtun_filter {
  chain in  { type filter hook input priority -10; udp dport $PORT accept; }
  chain fwd { type filter hook forward priority -10; iifname "bond0" accept; oifname "bond0" ct state established,related accept; }
}
NFT
nft delete table ip bondtun_nat 2>/dev/null || true
nft delete table inet bondtun_filter 2>/dev/null || true
nft -f /etc/nftables.d-bondtun.conf
# reload the rules at boot too
cat > /etc/systemd/system/bondtun-nat.service <<UNIT
[Unit]
Description=Bondtun NAT rules
Before=bondtun.service
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'nft delete table ip bondtun_nat 2>/dev/null; nft delete table inet bondtun_filter 2>/dev/null; nft -f /etc/nftables.d-bondtun.conf'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
command -v ufw >/dev/null 2>&1 && ufw allow $PORT/udp >/dev/null 2>&1 || true

printf '#!/bin/sh\ncat /run/bondtun.stats\n' > /usr/local/bin/bondtun-stats && chmod +x /usr/local/bin/bondtun-stats

systemctl daemon-reload
systemctl enable -q bondtun-nat bondtun
systemctl restart bondtun
sleep 1
systemctl is-active --quiet bondtun || { journalctl -u bondtun -n 30 --no-pager; exit 1; }

IP=$(curl -fsS4 https://ifconfig.me 2>/dev/null || ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
LINE="$NAME = $IP:$PORT, $KEY"
echo "$LINE" > /root/vpn-clients/bondtun-exit.txt
echo
echo "OK  exit '$NAME' is running. Paste this under [Exit] in the app's Config:"
echo
echo "$LINE"
