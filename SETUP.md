# Bondtun 4

Surge-style iPhone/iPad app on the mqvpn multipath engine, plus line sharing
between your own devices.

| Piece | Where |
|---|---|
| iPhone/iPad app (Home, Lines, Rules, Location, More) | `ios/App` |
| Tunnel extension (engine glue from mqvpn, Apache-2.0, modified) | `ios/Tunnel`, `ios/Shared` |
| Line sharing (relay paths + lender), C | `relay/bt_relay.c` |
| S26 app "Bondtun Share" (lends its cellular + Wi-Fi uplink) | `android/`, `core/lender.go` |
| Exit server setup (also adds new locations) | `tools/exit-server.sh` |
| Engine version | `engine.lock` |

## Server (once, and for every new location)

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/exit-server.sh | sh

It prints an `mqvpn://` link: in the app, Location → Paste server link.

## Devices
- iPhone / iPad: install from TestFlight, paste the link, Lines → Make a new team key.
- S26: install Bondtun Share (`sh tools/apk-share.sh` on the server serves the APK),
  enter the same team key, Start.

## Modes
| Mode | Engine | Extras |
|---|---|---|
| Speed | wlb scheduler, TCP streams, QUIC reorder | Call ports copied on every line |
| Calls | minrtt, every UDP packet copied on every line | |
| Money | failover (one line, others standby) | Apple 17.0.0.0/8 + Go direct rules skip the exit |
| Security | wlb + kill switch (includeAllNetworks) | Go direct rules ignored |

## Tests (Linux)
`relay/test/harness.c` runs the real engine (server + client) with one direct
line and borrowed lines through the C or Go lender; `relay/test/linkemu` shapes
the lines. `go test ./core` covers the Go lender.
