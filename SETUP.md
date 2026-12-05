# Bondtun 4

Surge-style iPhone/iPad and Android apps on the mqvpn multipath engine, plus
line sharing between your own devices.

| Piece | Where |
|---|---|
| iPhone/iPad app (Home, Lines, Rules, Location, More) | `ios/App` |
| Tunnel extension (engine glue from mqvpn, Apache-2.0, modified) | `ios/Tunnel`, `ios/Shared` |
| Line sharing (relay paths + lender), C | `relay/bt_relay.c` |
| Android app for the S26 (bonds its own lines, skip-the-VPN apps, lends its lines) | `android/bondtun` |
| Line lender used by the Android app (Go, gomobile) | `core/lender.go`, `mobile/` |
| Exit server setup (also adds new locations) | `tools/exit-server.sh` |
| Engine version | `engine.lock` |

## Server (once, and for every new location)

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/exit-server.sh | sh

It prints an `mqvpn://` link: in the app, Location → Paste server link.

## Devices
- iPhone / iPad: install from TestFlight, paste the link, Lines → Make a new team key.
- S26: open https://github.com/aegisdigitalsolutions/bondtun/releases/download/android-latest/Bondtun.apk
  in Chrome and install (it replaces Bondtun Share). Test builds from branches:
  `.../download/android-test/Bondtun.apk`. (Or on the server:
  `sh ~/bondtun/tools/apk-share.sh [BRANCH]`, which needs `gh` logged in.)
  Then Location → paste the server link, Lines → paste the team key → Share on.

## Modes
| Mode | Engine | Extras |
|---|---|---|
| Speed | wlb scheduler, TCP streams, QUIC reorder | Call ports copied on every line |
| Calls | minrtt, every UDP packet copied on every line | |
| Money | failover (one line, others standby) | iPhone: Apple 17.0.0.0/8 + Go direct rules skip the exit. Android: skip-the-VPN apps + Go direct |
| Security | wlb + kill switch | Go direct rules (and Android's skip list) ignored |

On Android, Wi-Fi and cellular both carry traffic from the first packet in
Speed, Calls and Security (the stock mqvpn app keeps cellular as standby).
IPv6 always goes into the tunnel; private ranges and the hotspot stay outside.

## Tests (Linux)
`relay/test/harness.c` runs the real engine (server + client) with one direct
line and borrowed lines through the C or Go lender; `relay/test/linkemu` shapes
the lines. `go test ./core` covers the Go lender.

## Android build
CI (`.github/workflows/android-apk.yml`) builds the pinned engine for arm64
(cached), the lender with gomobile, copies `android/bondtun` into the engine's
`android/` Gradle project as `:bondtun`, and builds the signed APK (artifact
`bondtun-android-apk`). The iOS workflow only runs on iOS changes.
