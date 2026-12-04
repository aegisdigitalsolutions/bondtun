# Bondtun — your own bonding VPN (iPhone/iPad app)

Bonds the S26 hotspot (through its sing-box proxy) and the iPhone's own cellular
into one tunnel to your Linode bond server (UDP 4443).

Built in the cloud by GitHub Actions (macOS runner) and delivered via TestFlight —
no Mac needed.

## Secrets the workflow needs (GitHub → repo → Settings → Secrets and variables → Actions)
| Name | Value |
|---|---|
| TEAM_ID | 10-character Apple Team ID (developer.apple.com → Membership) |
| BUNDLE_PREFIX | e.g. `com.jeff` → app = `com.jeff.bondtun`, extension = `com.jeff.bondtun.tunnel` |
| ASC_KEY_ID | App Store Connect API key ID |
| ASC_ISSUER_ID | App Store Connect issuer ID |
| ASC_KEY_P8 | full text of the AuthKey_XXXX.p8 file, including the BEGIN/END lines |

## In the app
- Server: `<linode-ip>:4443`  · Key: from `/root/vpn-clients/bondtun.txt`
- Tunnel address: 10.77.0.2 / .3 / .4 (one per device)
- S26: `auto` (finds the hotspot), an IP, or `off` (plain Wi-Fi)
- Live per-path stats in the app, and `bondtun-stats` on the server.

Only one VPN runs at a time on iOS: turn Surge off while Bondtun is on.

## Profiles
| Profile | What it does |
|---|---|
| Speed | Every line is its own lane. Big transfers are spread over all lanes; each connection has its own re-order queue, so a slow lane only delays its own connection. Calls ride the two best lanes. |
| SIP | Call packets go over every line at once; other connections stay on one line each. |
| Money | Each connection stays on one line (address never changes mid-session); Apple's 17.0.0.0/8 (Apple Pay, Wallet, iCloud) skips the tunnel. |
| Security | Speed + kill switch (nothing leaves outside the tunnel). |

## Updating the server
Lanes need the new server build. On the Linode, as root:

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/update-server.sh | sh

Until the server is updated, the app falls back to Streaming automatically.

## Config (Config tab)
Surge-style text: `[General]`, `[Exit]` (one line per server/location), `[Rule]`.
Rules pick how each connection is carried: `SPEED` (all lanes), `SIP` (copied on
every lane), `MONEY` (one steady lane), `PROFILE`, `DIRECT` (skip the exit, IP-CIDR only).
The phone learns domains from DNS answers, so DOMAIN rules work without a proxy.
The profile picked on Home wins over `profile =` in the config.

## Adding a location
Make a new small Ubuntu server in any region, then as root:

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/install-exit.sh | sh -s -- tokyo

Paste the line it prints under `[Exit]`, then pick it under Location on Home.
