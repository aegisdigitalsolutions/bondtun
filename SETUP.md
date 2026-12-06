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
| The server on Bondtun's engine, and its own sending | `tools/server-engine.sh`, `/etc/mqvpn/bondtun.conf` |
| Engine version | `engine.lock` |

## Server (once, and for every new location)

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/exit-server.sh | sh

It prints an `mqvpn://` link: in the app, Location → Paste server link.

### The server on Bondtun's engine
`exit-server.sh` installs the stock mqvpn release. This builds the same pinned
engine the phones run, with Bondtun's changes, and swaps it in (keys, users,
`server.conf` and the link stay as they are; the old engine is kept):

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/server-engine.sh | bash

Back to the engine it had: `... | bash -s -- --rollback`. Run it again after an
engine change. It adds `/etc/mqvpn/bondtun.conf`, the server's own sending
(your downloads): every `[BBR2]` / `[BBR]` number with the engine's own value,
and `[Send]` (limit, follow-%, queues, hold limit), all commented out, so as
written it changes nothing. Take the `#` off a line, set it, and
`systemctl reset-failed mqvpn-server; systemctl restart mqvpn-server` (systemd
refuses a 4th start within a minute without the reset); the log lists what it
took (`journalctl -u mqvpn-server --no-pager | grep bondtun.conf`).

## Devices
- iPhone / iPad: install from TestFlight, paste the link, Lines → Make a new team key.
- S26: open https://github.com/aegisdigitalsolutions/bondtun/releases/download/android-latest/Bondtun.apk
  in Chrome and install (it replaces Bondtun Share). Test builds from branches:
  `.../download/android-test/Bondtun.apk`. (Or on the server:
  `sh ~/bondtun/tools/apk-share.sh [BRANCH]`, which needs `gh` logged in.)
  Then Location → paste the server link, Lines → paste the team key → Share on.

## Profiles (iPhone)
Every setting lives in a profile: a `.conf` text file (Surge-style
`[General]`, `[Engine]`, `[Lines]`, `[Rule]`, `[Location]`). Edit it in the
Profile tab (forms for every key, or Edit as text), switch profiles there or
on Home, and drop `.conf` files into Files → On My iPhone → Bondtun. Changes
apply on their own while connected. The default profile lists every setting
with a note; `ios/App/ProfileKeys.swift` is the full table.

Profiles from a link update themselves (`#!MANAGED-CONFIG <url> interval=…`
as the first line) and keep the phone's own locations, team key and device
name, so a shared profile never holds server keys. The recommended one:

    https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/profiles/Bondtun.conf

Profile → Add from a link.

## Countries (VPN provider)
Location → Countries → Sign in to a VPN provider (connected, on your direct
location): the provider's OpenVPN login and its `.ovpn` files (or the
`.zip`). The server's agent (installed by `exit-server.sh`, reachable only
through the tunnel with the server key) runs `tools/exit-locations.sh` and the
countries appear in Location. Free plans: one country at a time. From a
terminal instead: put the files in `/root/exits` and run `exit-locations.sh`.

The S26 stays one fixed setup: one switch, lends its lines.

## Tests (Linux)
`relay/test/harness.c` runs the real engine (server + client) with one direct
line and borrowed lines through the C or Go lender; `relay/test/linkemu` shapes
the lines. `go test ./core` covers the Go lender.

## Android build
CI (`.github/workflows/android-apk.yml`) builds the pinned engine for arm64
(cached), the lender with gomobile, copies `android/bondtun` into the engine's
`android/` Gradle project as `:bondtun`, and builds the signed APK (artifact
`bondtun-android-apk`). The iOS workflow only runs on iOS changes.
