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
