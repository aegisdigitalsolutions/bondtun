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

## Staying connected (iPhone, iPad)
Home → Stay connected (profile `on-demand`, on by default) is iOS's Connect On
Demand: iOS brings Bondtun back after it ends the tunnel, a restart or an app
update. To turn Bondtun off, use the app; switched off in iOS Settings it comes
straight back (there, ⓘ → Connect On Demand turns that off). When the server
doesn't answer, traffic goes direct after `go-direct-after` seconds, at a start
too. More → Drops and reconnects lists every drop and why.

The Home Screen widget shows if Bondtun is up and reconnects it with one tap
(iOS 17 or later). It needs its own signing, once:
1. developer.apple.com → Identifiers → + → App IDs → App → bundle ID
   `com.faxe.bonding.widget`, with Network Extensions turned on.
2. Profiles → + → App Store Connect → that App ID → your certificate → download.
3. `base64 -w0 FILE.mobileprovision` into the GitHub secret `PROFILE_WIDGET_B64`
   (or save it as `~/signing/widget.mobileprovision` and run
   `tools/set-signing.sh`).

Without that secret the app is built as before, with no widget.

## Backup server
A second server of yours that a device can go to. Nothing of it runs until you
turn it on, on each device by itself:
1. Location → paste the second server's `mqvpn://` link.
2. Location → Backup server → pick it. "Switch to … now" moves you there; the
   server you left becomes the backup, so the same button takes you back.
3. More → Switches → "Switch to the backup server by itself" (off): after 20
   seconds without an answer while the device has signal, it goes there alone.
   It stays until you tap Go back on Home, or until the backup stops answering
   too; with both down it tries them in turn, 40 to 60 seconds each.

Calls and downloads cut at every switch: the other server has another address.
Devices only see each other (the super network) while on the same server.

The second one has to be a server that runs. A hosting company's automatic
backups are saved copies of the disk: nothing answers there until you deploy one
as a new server. Either way works:
- A new server: `tools/exit-server.sh` on it, as for the first. Its own key.
- A copy of the first (its snapshot deployed as a new server): the same key and
  the same 10.8.0.x addresses, which is fine, the two never talk to each other.
  Paste the link again with the copy's address. It also runs copies of
  everything else that was on it (countries through your VPN provider, MDM):
  a free provider plan allows one connection, so turn those off on the copy.

## Wi-Fi Aware test (More → Switches → Wi-Fi Aware test)
Checks whether devices can link directly, with no hotspot. Off by
default: switch it on, open it below the switch, and start it. Pair each two
devices once, set one device to Answers and the others to Connects (two set
the same don't link), press Start in the tunnel on each, lock them for five
minutes, then read the longest silence and Copy results.

Lines over such links are a separate setting, also off by default: Lines →
Links → Wi-Fi Aware, Answers on one iPhone or iPad and Connects on the others.
The iPhone and iPad need Wi-Fi Aware turned on for `com.faxe.bonding` and
`com.faxe.bonding.tunnel` (Identifiers), then both profiles regenerated. Without
it the app is built as before and that half of the test is off.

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

## Device profiles (certificates, DNS, Wi-Fi) and S26 settings
On the server, as root (it asks for your home Wi-Fi; Enter skips it):

    curl -fsSL https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/device-profiles.sh | DOMAIN=faxespeed.com bash

Termius → SFTP → `/root/bondtun-profiles` → download the files to the device.
Your CA's key stays on the server, and the CA can only vouch for your domain
and the tunnel's addresses (never someone else's site), so trusting it can't
be used against you. On its own it changes nothing until something on your
server uses a certificate from it (your MDM, a DNS server of your own).

iPhone / iPad: open each `.mobileconfig` in Files, then Settings → General →
VPN & Device Management → install it.
- `Bondtun-CA`: then Settings → General → About → Certificate Trust Settings
  → turn on Bondtun Root CA.
- `Encrypted-DNS`: then Settings → General → VPN & Device Management → DNS →
  pick it. Lookups go over HTTPS whenever the tunnel isn't carrying them.
- `Home-WiFi`: joins your home Wi-Fi on its own with one fixed address, so the
  S26 ↔ iPhone line sharing doesn't get reshuffled.
- With the MDM running: `mdm install all /root/bondtun-profiles/FILE` instead.

Two eSIMs on one iPhone: data runs on one at a time. Settings → Cellular →
Cellular Data → turn off Allow Cellular Data Switching (each switch is a
drop); keep data on the stronger eSIM; on it, Voice & Data → LTE or 5G On
rather than 5G Auto if 5G is patchy where you are.

S26 (Samsung settings):
- Settings → Connections → More connection settings → VPN → Bondtun ⚙ →
  Always-on VPN: Android restarts Bondtun after a crash, update or reboot.
  ("Block connections without VPN" is your call: with it, no internet while
  the server is down.)
- Settings → Battery → Background usage limits → Never sleeping apps → add
  Bondtun (Samsung's own sleep list, separate from Android's battery setting).
- Settings → Connections → Wi-Fi → ⋮ → Intelligent Wi-Fi → Switch to mobile
  data: off, so the S26 doesn't drop your Wi-Fi (and the lines it lends on it)
  when the Wi-Fi looks weak.
- Your home Wi-Fi → ⚙ → MAC address type → Phone MAC (one fixed address).
- Data saver off (or Bondtun allowed with it on).
- The CA: Settings → Security and privacy → More security settings → Install
  from device storage → CA certificate → `bondtun-ca.crt`.
- Several links between your devices at once: every device looks for the others
  on its Wi-Fi, its own hotspot, Bluetooth and cables, and lends on all of
  them. Links (its own tab on the S26, the first half of Lines on iPhone and
  iPad) lists every device and every link to it, each with its own switch. New
  Wi-Fi and hotspot links are used by themselves unless you turn that off;
  Bluetooth and cables wait for their switch, because Bluetooth internet (below)
  already joins by itself. Links also has a main line and a backup line for each
  device: the main line carries everything, and the backup takes over when it
  fails. All together (the default) bonds every line instead. A device reached
  over two switched-on links is one line: it uses Wi-Fi or a hotspot first, and
  Bluetooth or a cable when that stops. For several devices on Bluetooth, let
  the S26 share: turn its Bluetooth tethering on first, then connect each
  device. Give every device its own name (Lines → This device's name), or two
  count as one.
- Who pulls from whom: Links has a direction for each device, Both ways (the
  default), Only pull, Only lend or Neither, and shows what each side pulls from
  the other right now. One device can set both ends: it stops pulling itself, and
  it turns the other one away. Both devices need this version for the second
  part. The two main switches above it (pull from my other devices, lend this
  one's lines) go first: with one off, that direction is off for every device.
  On iPhone and iPad lending is off until you turn it on.
- Which line gets pulled from more: Links → Priority, First, Normal or Last for
  each line. First lines are filled before the others, and what doesn't fit goes
  on to the next. A change applies at once. Each device keeps its own, outside
  the profile, so a new profile doesn't change it. It orders uploads by itself;
  downloads follow once the server runs this version's engine. It needs
  scheduler wlb or wlb-udp-pin and no main line. Bluetooth internet stays an
  extra line and calls keep their own line (call-line) whatever the order.
- An iPhone's cellular as one more line for the S26: Profile → Lines →
  borrow-cellular on (or Pull from my other devices in Links). On the iPhone: join the
  S26's Wi-Fi hotspot (or share its own hotspot or Bluetooth with the S26),
  connect Bondtun, Lines → Share this device's cellular (same team key). It uses
  the iPhone's data. Home shows the line by the iPhone's name; when the iPhone
  leaves, the S26 drops it within about 10 seconds and carries on. Two iPhones
  need two different names (Lines → This device's name) to count as two lines.
- Internet over Bluetooth (S26, iPhone and iPad): an extra line whenever it is
  connected. It adds about 2 Mbps to uploads; downloads and calls stay on the
  faster lines, unless none of them works. Home shows it as Bluetooth, Extra.
  Uploads use it only in the TCP lane (`[Engine] tcp-lane = true`). Being
  paired is not enough: the other phone has to share its internet over
  Bluetooth. While that phone's cellular is already borrowed in Links, over any
  link, its Bluetooth internet waits: both are the same SIM. With a main and a
  backup line picked in Links, only those two are used.
  `[Lines] bluetooth = off` never uses it.
- If something got worse after an update, switch one piece off at a time
  under More → Switches, the same on every device (it reconnects by itself, and
  stays off when the profile updates). In the profile they are:
  `[Lines] call-line = off` (calls on their own line), `[Lines] bluetooth = off`,
  `[Engine] rescue-uploads = false` (uploads kept off a dying line),
  `[Engine] thin-confirmations = false` (fewer download confirmations),
  `[BBR2] max-queue-ms = 0` (no limit on what waits on one line; profile only), and on
  the iPhone `[General] on-demand = false` (stay connected). Links has a switch
  for each link to another device.
- Two SIMs (experimental): profile `[Lines] both-sims = true`, plus the
  "Both SIMs" paste below once. If the S26's modem can't run both SIMs' data
  at once, it won't work; a hotspot for the second SIM always does.

S26 one-time shell (Developer options → Wireless debugging, then an on-phone
shell such as aShell with Shizuku, or `adb shell` in front of each line from
a computer). The app is called Bondtun but its Android package is
`com.faxe.bondrelay`, kept from Bondtun Share so it installs over it. It is one
app in one process (the VPN service and the lender included), so these
commands and the Samsung "Never sleeping apps" entry cover all of it:

    dumpsys deviceidle whitelist +com.faxe.bondrelay
    cmd appops set com.faxe.bondrelay RUN_ANY_IN_BACKGROUND allow
    cmd appops set com.faxe.bondrelay RUN_IN_BACKGROUND allow
    settings put global mobile_data_always_on 1

(battery whitelist for good, allowed to run in the background, cellular data
kept up while on Wi-Fi.)

Both SIMs (only for `[Lines] both-sims = true`; one line, paste it whole):

    U=$(cmd package list packages -U com.faxe.bondrelay | sed 's/.*uid://'); pm grant com.faxe.bondrelay android.permission.READ_PHONE_STATE; C=$(settings get global uids_allowed_on_restricted_networks); case ";$C;" in *";$U;"*) ;; ";null;"|";;") settings put global uids_allowed_on_restricted_networks $U ;; *) settings put global uids_allowed_on_restricted_networks "$C;$U" ;; esac; settings get global uids_allowed_on_restricted_networks; dumpsys telephony.registry | grep -o -i 'maxActiveData[a-z]*=[0-9]*' | head -1

It lets Bondtun see your SIMs, and adds Bondtun to Android's list of apps
allowed on restricted networks (the setting `uids_allowed_on_restricted_networks`,
which keeps any numbers already there). Android only gives the second SIM's
data to such apps. It survives reboots and app updates. The last line it
prints is the modem: `MaxActiveDataSubscriptions=2` means both SIMs' data can
run at once; `=1` means one at a time, and both-sims can't help. To undo:
`settings delete global uids_allowed_on_restricted_networks`.

If the Event log says the other SIM's data isn't up, run this while Bondtun is
connected with both-sims on (Bondtun keeps asking, so the dump shows why
Android holds it back); it writes `bondtun-phone.txt` to Downloads:

    dumpsys activity service com.android.phone > /sdcard/Download/bondtun-phone.txt; grep -o -i -m2 'mMaxDataAttachModemCount=[0-9]*' /sdcard/Download/bondtun-phone.txt; ls -l /sdcard/Download/bondtun-phone.txt

## Countries (VPN provider)
Location → Countries → Sign in to a VPN provider (connected, on your direct
location): the provider's OpenVPN login and its `.ovpn` files (or the
`.zip`). The server's agent (installed by `exit-server.sh`, reachable only
through the tunnel with the server key) runs `tools/exit-locations.sh` and the
countries appear in Location. Free plans: one country at a time. From a
terminal instead: put the files in `/root/exits` and run `exit-locations.sh`.

The S26 stays one fixed setup: one switch, lends its lines, and borrows an
iPhone's cellular when borrow-cellular is on.

## Your server from inside the app (More → Switches)
Two switches, both off until you turn them on, on each device by itself:
Server buttons (status, live log, full check, restart, update, go back to the
first engine, reboot) and Server terminal (a full SSH terminal). Then Open
Server, just below them.

- It is SSH on the device's own Wi-Fi or cellular, not through the tunnel, so it
  works while Bondtun is down. If none of those gets through, it goes the
  device's normal way, and the screen says so.
- Set up once per device and server: type the server's password (used once, not
  kept), or run the command the app copies in Termius. The first time it shows
  the server's key to compare; after that a server with another key is refused.
- Each device makes its own key. It stays on that device, behind Face ID, Touch
  ID or the passcode (S26: fingerprint or screen lock), and is in no profile,
  log or backup. Two minutes after you leave the screen it locks again.
- Lost a device? From another one's terminal, delete its line (it ends in
  `bondtun-` and the device's name) from `~/.ssh/authorized_keys`.
- Update and the engine rollback run on the server by themselves, so they finish
  even if the phone drops off. The buttons need root, or an account whose sudo
  asks for no password.

The SSH part is Go for both apps (`serverctl/`, `go test ./serverctl`), the
terminal is xterm.js in one page (`terminal/`, made by `terminal/build.sh`).

## Getting back in when the tunnel breaks
Or with Bondtun itself: More → Switches → Server buttons, above.

Keep the server's plain SSH (port 22 on its public address) open and never
limit it to the tunnel: none of the Bondtun scripts touch it, and it is the way
back when an engine or location change breaks the tunnel. Save your hosting
provider's web console login too, for when SSH itself is cut off.

- Engine change broke it: `... server-engine.sh | bash -s -- --rollback`, then
  `systemctl reset-failed mqvpn-server; systemctl restart mqvpn-server` and
  check `journalctl -u mqvpn-server -n 30 --no-pager`. If `bondtun.conf` was
  the change, put the `#` back on the line you set and restart.
- A country location misbehaves: pick the direct location in the app. Each
  country runs as its own `bondtun-entry@N` / `bondtun-exit@N` pair on its own
  port, so the main server (`mqvpn-server`) keeps working without them. To see
  why: `journalctl -u 'bondtun-exit@*' -n 30 --no-pager`.
- Remove one bad country: delete its `.ovpn` from `/root/exits` and run
  `exit-locations.sh` again. It rebuilds the list and drops the leftovers, and
  the numbers can shift, so paste the new links in the apps.
- Turn all countries off:

      systemctl disable --now bondtun-exits 'bondtun-exit@*' 'bondtun-entry@*'

  Run `exit-locations.sh` again to bring them back.

## Tests (Linux)
`relay/test/harness.c` runs the real engine (server + client) with one direct
line and borrowed lines through the C or Go lender; `relay/test/linkemu` shapes
the lines. `go test ./core` covers the Go lender.

## Android build
CI (`.github/workflows/android-apk.yml`) builds the pinned engine for arm64
(cached), the lender with gomobile, copies `android/bondtun` into the engine's
`android/` Gradle project as `:bondtun`, and builds the signed APK (artifact
`bondtun-android-apk`) and runs `go test ./core/`. It runs on changes to
`android/`, `core/`, `mobile/`, the C relay (`relay/bt_relay.*`, for borrowing),
`engine.lock`, the engine and Android patches,
and the workflow itself. The iOS workflow (`ios-ipa.yml`) runs on changes to
`ios/`, the C relay (`relay/bt_relay.*`, compiled into the tunnel),
`engine.lock`, the engine patches, and the workflow itself; the Go lender is
Android only. Every push builds, only `main` goes to TestFlight. Nothing in CI
runs `relay/test/harness.c` or `relay/test/reactor_test.sh` (the S26's side of
borrowing, lender loss included) yet: run them by hand after a relay or engine
change.
