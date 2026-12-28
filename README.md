# Bondtun

A multipath bonding VPN: an iPhone/iPad app and an Android app (built for the
Samsung S26) that spread one tunnel across every line a device has, cellular
and Wi-Fi, plus the lines your other devices lend it. All of it runs on the
[mqvpn](https://github.com/mp0rta/mqvpn) multipath QUIC engine, pinned in
`engine.lock`.

Setup, server install and device settings are in [SETUP.md](SETUP.md).

## How it fits together

```
 iPhone / iPad ─┐  own lines (cell, Wi-Fi)          ┌──────────────┐
                ├────────────────────────────────── │ exit server  │── internet
 S26 (Android) ─┘  borrowed lines, via a lender ─── │ (mqvpn)      │
                   on the local network             └──────────────┘
```

- **Engine.** Every device runs the same pinned mqvpn build, with Bondtun's
  changes applied by `tools/engine-patches.sh` (Android extras:
  `tools/android-patches.sh`). Each line is one engine path; the engine
  schedules packets across them and encrypts end to end.
- **Line sharing.** A device that lends its lines runs a *lender*, a small UDP
  relay (port 4600) that forwards already-encrypted engine datagrams to the
  exit server out of a chosen line. A device that borrows adds one engine path
  per borrowed line, pointed at the lender. Only devices with the same team key
  can use each other's lines. Wire format: `relay/bt_relay.h`.
  - C lender and relay paths: `relay/bt_relay.c` (used by iOS; its relay paths
    also by the S26, `tools/android/BorrowedLines.kt`).
  - Go lender, same wire format: `core/lender.go`, bound for Android through
    gomobile in `mobile/`.
- **iPhone / iPad** (`ios/`). `App/` is the SwiftUI app (Home, Lines, Rules,
  Location, profiles). `Tunnel/` is the packet tunnel extension that drives the
  engine (`MqvpnEngine.swift`), binds paths to lines (`PathBinder.swift`) and
  borrows or lends lines (`RelayManager.swift`). `Shared/` holds code both use.
  Settings live in Surge-style `.conf` profiles (`profiles/`,
  `ios/App/ProfileKeys.swift`).
- **Android** (`android/bondtun`). Bonds the S26's own lines, keeps chosen apps
  out of the VPN, lends its lines, and can borrow an iPhone's cellular
  (`[Lines] borrow-cellular`, off by default). CI builds it inside the engine's Gradle
  project.
- **Server control** (`serverctl/`, `terminal/`). SSH to the exit server from
  inside both apps, on the phone's own lines and not through the tunnel: buttons
  and a terminal, off by default. Go through gomobile; each app keeps its own
  key and lock (`ServerControl.swift`, `ServerControl.kt`).
- **Exit server** (`tools/`). `exit-server.sh` installs mqvpn and the Bondtun
  agent (`bondtun-agent.py`: VPN-provider country locations and the device
  list, reachable only through the tunnel). `server-engine.sh` swaps in the
  patched engine. `device-profiles.sh` and `mdm-server.sh` make certificates,
  DNS and Wi-Fi profiles and run an optional MDM.

## Builds and tests

GitHub Actions builds the iOS app for TestFlight (`ios-ipa.yml`), the Android
APK (`android-apk.yml`, which also runs `go test ./core`), the server engine,
device profiles and MDM. `ios/Tests/main.swift` holds the Swift tests;
`relay/test/` runs the real engine with borrowed lines on Linux.

`core/` also still contains the pre-mqvpn bonding transport (`client.go`,
`endpoint.go`, `tun_linux.go`). No app uses it any more; only its tests do.
