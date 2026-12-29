// Profile tests: CI compiles this with the app's model files and the shared
// files for macOS and runs it before building the app (see ios-ipa.yml).
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, file: String = #file, line: Int = #line) {
    if !ok {
        failures += 1
        print("FAIL line \(line): \(what)")
    }
}

// 1. The default profile reads back clean, with the defaults in force.
let template = ProfileCodec.template()
let t = ProfileCodec.parse(template)
check(t.diagnostics.filter { $0.isError }.isEmpty, "template has no errors: \(t.diagnostics)")
check(t.config.string(K.scheduler) == "wlb-udp-pin", "default scheduler")
check(t.config.bool(K.dnsBoost), "dns-boost on by default")
check(!t.config.bool(K.tcpLane), "tcp lane off by default")
check(t.config.int(K.uploadQueue) == 32, "upload queue 32")
check(t.config.rules.count == RulePresets.calls.count, "default BOOST rules: \(t.config.rules.count)")
check(t.config.exits.isEmpty, "no locations in the template")
check(!t.config.isSet(K.logLevel), "advanced keys start as notes")
for key in ProfileKeys.all {
    check(template.contains("\(key.name) ="), "template lists \(key.id)")
}

// 2. A setting changed on a screen is written in place; everything else stays.
var old = t.config
var new = old
new.set(K.scheduler, "minrtt")
new.set(K.logLevel, "debug")          // was a note: becomes a setting in place
new.set(K.dnsBoost, nil)              // back to the default: the line becomes a note
let written = ProfileCodec.write(config: new, previous: old, into: template)
let w = ProfileCodec.parse(written)
check(w.config.string(K.scheduler) == "minrtt", "scheduler written")
check(w.config.string(K.logLevel) == "debug", "log-level uncommented")
check(!w.config.isSet(K.dnsBoost) && w.config.bool(K.dnsBoost), "dns-boost back to default")
check(written.contains("scheduler = minrtt") && !written.contains("scheduler = wlb-udp-pin"), "scheduler line replaced")
check(written.contains("# dns-boost = true"), "reset key kept as a note")
let before = template.components(separatedBy: "\n").count
let after = written.components(separatedBy: "\n").count
check(before == after, "no lines added or lost (\(before) -> \(after))")
check(written.contains("# Bondtun profile"), "notes kept")

// 3. Hand-written profile: unknown things warn, bad values fail, the rest works.
let hand = """
#!MANAGED-CONFIG https://example.com/p.conf interval=3600 strict=false
# my profile
[General]
dns-server = 9.9.9.9, 1.1.1.1
location = Japan
mystery = 1
kill-switch = maybe
[Engine]
copy-to-every-line = 5060, 3478   # calls
path-mtu = 1350
upload-queue = 4
[Lines]
cellular = backup
team-key = abc def
[Rule]
# Banks
DOMAIN-SUFFIX,chase.com,DIRECT
# IP-CIDR,17.0.0.0/8,DIRECT
DST-PORT,5060,BOOST
DOMAIN,ads.example.com,REJECT
DST-PORT,5060,DIRECT
nonsense
[Location]
Miami = mqvpn://203.0.113.5:10020?key=a%2Bb/c%3D&pin=PIN1
Japan = mqvpn://203.0.113.5:10021?key=a%2Bb/c%3D&pin=PIN1&flag=%F0%9F%87%AF%F0%9F%87%B5&relay=1
[Proxy]
x = y
"""
let h = ProfileCodec.parse(hand)
check(h.managed?.url.absoluteString == "https://example.com/p.conf" && h.managed?.interval == 3600, "managed header")
check(h.config.list(K.dnsServer) == ["9.9.9.9", "1.1.1.1"], "dns list")
check(h.config.string(K.copyToEveryLine) == "5060, 3478", "inline note stripped")
check(h.config.int(K.pathMTU) == 1350, "path-mtu")
check(h.config.int(K.uploadQueue) == 4, "an unusual upload-queue is kept as typed")
check(!h.config.isSet(K.killSwitch), "bad bool rejected")
check(h.config.string(K.teamKey) == "abc def", "text with spaces")
check(h.config.rules.count == 4, "rules incl. switched-off one: \(h.config.rules.count)")
check(h.config.rules.filter { !$0.enabled }.count == 1, "one rule off")
check(h.config.rules.first?.kind == .domainSuffix && h.config.rules.first?.action == .direct, "first rule")
check(h.config.exits.count == 2, "two locations")
check(h.config.currentExit?.name == "Japan", "location picks Japan")
check(h.config.currentExit?.relayed == true, "relay flag")
check(h.config.currentExit?.flag == "🇯🇵", "flag decoded")
check(h.config.exits.first?.key == "a+b/c=", "key decoded with + kept: \(h.config.exits.first?.key ?? "nil")")
let errors = h.diagnostics.filter { $0.isError }.map { $0.line }
let warnings = h.diagnostics.filter { !$0.isError }.map { $0.line }
check(errors.contains(7), "kill-switch = maybe is an error (line 7): \(errors)")
check(!errors.contains(11) && warnings.contains(11), "upload-queue = 4 is unusual, not refused (line 11)")
check(errors.contains(21) && errors.contains(22), "bad rules are errors (21, 22): \(errors)")
check(warnings.contains(6), "unknown key warns (line 6): \(warnings)")
check(warnings.contains(26), "unknown section warns (line 26): \(warnings)")
check(h.diagnostics.filter { $0.isError }.count == 3, "exactly 3 errors: \(h.diagnostics)")

// 4. Same text, same ids (lists keep their rows across reloads).
let h2 = ProfileCodec.parse(hand)
check(h.config.exits.map { $0.id } == h2.config.exits.map { $0.id }, "stable location ids")
check(h.config.rules.map { $0.id } == h2.config.rules.map { $0.id }, "stable rule ids")

// 5. Rules and locations written back read the same.
var r1 = h.config
var r2 = r1
r2.rules.append(Rule(kind: .ipRange, value: "2001:db8::/32", action: .block))
r2.rules[0].enabled = false
var tokyo = Exit(name: "Tokyo", flag: "🗼", host: "198.51.100.7", port: 10030, key: "k&y=1 2", pin: "", insecure: true)
tokyo.relayed = true
r2.upsert(tokyo)
r2.update({ var e = r2.exits[1]; e.name = "Japan East"; return e }())
let rw = ProfileCodec.write(config: r2, previous: r1, into: hand)
let rp = ProfileCodec.parse(rw)
check(rp.config.rules.count == 5, "rule added: \(rp.config.rules.count)")
check(rp.config.rules.first?.enabled == false, "rule switched off")
check(rw.contains("IP-CIDR6,2001:db8::/32,REJECT"), "IPv6 range written as IP-CIDR6")
check(rw.contains("# Banks"), "rule notes kept")
check(rp.config.exits.map { $0.name } == ["Miami", "Japan East", "Tokyo"], "locations: \(rp.config.exits.map { $0.name })")
check(rp.config.currentExit?.name == "Japan East", "renamed location stays selected")
let tk = rp.config.exits.last
check(tk?.key == "k&y=1 2" && tk?.insecure == true && tk?.relayed == true && tk?.flag == "🗼", "location fields round-trip")
check(rw.contains("x = y"), "unknown section left alone")

// 6. What the tunnel gets.
var c = ProfileCodec.parse(template).config
c.exits = [Exit(name: "Miami", host: "203.0.113.5", key: "k")]
let d = c.providerConfiguration(for: c.exits[0])
let split = SplitSettings(providerConfiguration: d)
check(split.scheduler == .wlbUdpPin, "the tunnel reads wlb-udp-pin")
check(split.redundantEnabled, "BOOST ports and DNS copied")
check(Set(split.redundantPorts) == Set([5060, 5061, 3478, 4500, 53]), "copied ports: \(split.redundantPorts)")
let tune = EngineTuning(providerConfiguration: d)
check(tune.uploadQueuePackets == 32 && tune.fairQueueBytes == 256 * 1024, "queue sizes reach the tunnel")
check(!tune.ipv6 && tune.serverScheduler && tune.congestion == nil, "tuning defaults")
check(HybridSettings(providerConfiguration: d)?.enabled == false, "tcp lane off")
check(ReorderSettings(providerConfiguration: d)?.ports == [443], "reorder 443")
check(PathPolicy(providerConfiguration: d).backup.isEmpty, "no backup lines by default")
check(BondtunTunnelConfig(providerConfiguration: d).borrowedLagLimitMs == 1000, "lag limit 1000 ms reaches the tunnel")
var lagOff = c
lagOff.set(K.borrowedLagLimit, "0")
check(BondtunTunnelConfig(providerConfiguration: lagOff.providerConfiguration(for: c.exits[0])).borrowedLagLimitMs == 0,
      "lag limit 0 (never) reaches the tunnel")
// A profile saved by the capped-Wi-Fi builds goes back to plain wifi = on, nothing else changes.
do {
    let old = "[Lines]\n# Use this phone's Wi-Fi as a line. auto: on, except on a capped Wi-Fi (capped-gateways, ...).\n" +
        "wifi = auto\n# Wi-Fi networks with a data cap, by their router's address.\ncapped-gateways = 192.168.1.254\n" +
        "cellular = backup\nborrow = false\n"
    let plain = ProfileCodec.dropCappedWifi(old)
    check(!plain.contains("capped") && !plain.contains("auto"), "capped Wi-Fi lines gone")
    let pc = ProfileCodec.parse(plain).config
    check(pc.string(K.wifi) == "on" && pc.string(K.cellular) == "backup" && !pc.bool(K.borrow), "wifi back to on, the rest kept")
    check(ProfileCodec.parse(ProfileCodec.dropCappedWifi("[Lines]\nwifi = lane\n")).config.string(K.wifi) == "on", "lane back to on")
    check(ProfileCodec.dropCappedWifi(template) == template, "a fresh profile is left alone")
    check(ProfileCodec.dropCappedWifi("[Lines]\nwifi = off\n") == "[Lines]\nwifi = off\n", "wifi = off is left alone")
}
// The website name the tunnel shows: only for a server link with the server's
// key, which the phone then checks the server by.
let sniKey = ProfileKeys.all.first { $0.id == K.sni }
check(sniKey?.problem("www.google.com") == nil && sniKey?.problem("") == nil, "a site name, or none")
check(sniKey?.problem("203.0.113.5") != nil && sniKey?.problem("www.google") == nil, "an IP is not a site name")
check(sniKey?.problem("-bad-.com") != nil && sniKey?.problem("a..com") != nil, "malformed names refused")
var named = c
named.set(K.sni, "WWW.Google.com")
let pinned = Exit(name: "Miami", host: "203.0.113.5", key: "k", pin: "abc")
check(ServerSettings(providerConfiguration: named.providerConfiguration(for: pinned), authKey: "k")?.serverName
      == "www.google.com", "site name with a keyed server link")
check(ServerSettings(providerConfiguration: named.providerConfiguration(for: c.exits[0]), authKey: "k")?.serverName
      == "", "no site name for a server link without a key")
check(ServerSettings(providerConfiguration: c.providerConfiguration(for: pinned), authKey: "k")?.serverName
      == "www.google.com", "www.google.com unless the profile says otherwise")
var bare = c
bare.set(K.sni, "")
check(ServerSettings(providerConfiguration: bare.providerConfiguration(for: pinned), authKey: "k")?.serverName
      == "", "sni = (empty): the server's address")

var allUDP = c
allUDP.set(K.copyToEveryLine, "all-udp")
let s2 = SplitSettings(providerConfiguration: allUDP.providerConfiguration(for: c.exits[0]))
check(s2.redundantEnabled && s2.redundantPorts.isEmpty, "all-udp = every UDP packet")
var noCopy = c
noCopy.rules = []
noCopy.set(K.dnsBoost, "false")
check(!SplitSettings(providerConfiguration: noCopy.providerConfiguration(for: c.exits[0])).redundantEnabled, "nothing copied")
var tuned = c
tuned.set(K.congestion, "cubic")
tuned.set(K.downloadLimit, "50")
tuned.set(K.cellular, "backup")
tuned.set(K.scheduler, "failover")
let td = tuned.providerConfiguration(for: c.exits[0])
check(EngineTuning(providerConfiguration: td).congestion == 2, "cubic")
check(EngineTuning(providerConfiguration: td).downloadLimitBytesPerSec == 6_250_000, "50 Mbit/s cap")
check(PathPolicy(providerConfiguration: td).backup == [.cellular], "cellular backup")
check(SplitSettings(providerConfiguration: td).usesBackupPaths, "failover uses backup lines")
check(c.systemOptions == AppConfig.SystemOptions(), "default iPhone options")
var ks = c
ks.set(K.killSwitch, "true")
check(!ks.systemOptions.includeAllNetworks, "kill switch leaves include-all-networks off (iOS can strand the phone offline)")
check(ProtectionSettings(providerConfiguration: ks.providerConfiguration(for: ks.exits[0])).killSwitch, "kill switch still holds the tunnel")
var ian = c
ian.set(K.includeAllNetworks, "true")
check(ian.systemOptions.includeAllNetworks, "include-all-networks on its own")

// 7. Settings saved before profiles become the first profile.
let legacyJSON = """
{"mode":"money","activeExit":"11111111-1111-1111-1111-111111111111",
 "exits":[{"id":"11111111-1111-1111-1111-111111111111","name":"Mia=mi","flag":"🇺🇸","host":"203.0.113.5","port":10020,"key":"k1","pin":"p","insecure":false}],
 "rules":[{"id":"22222222-2222-2222-2222-222222222222","kind":"domainSuffix","value":"chase.com","action":"direct","enabled":true}],
 "lines":{"wifi":true,"cellular":true,"borrow":false,"share":true,"teamKey":"tk","deviceName":"Jeff 15","peers":["192.168.42.1"]},
 "engine":{"reorderQUIC":true,"packetSize":"safe","autoReconnect":true,"dns":["1.1.1.1"],"dnsBoostSetting":false}}
"""
let legacy = try! JSONDecoder().decode(LegacyConfigV4.self, from: Data(legacyJSON.utf8))
let migrated = ProfileCodec.migrate(legacy)
let m = ProfileCodec.parse(migrated)
check(m.diagnostics.filter { $0.isError }.isEmpty, "migrated profile is clean: \(m.diagnostics)")
check(m.config.string(K.scheduler) == "failover" && m.config.string(K.cellular) == "backup", "money mode")
check(m.config.rules.contains { $0.kind == .ipRange && $0.value == "17.0.0.0/8" }, "Apple Pay rule added")
check(m.config.currentExit?.name == "Mia-mi", "location kept (name made safe): \(m.config.currentExit?.name ?? "nil")")
check(m.config.int(K.pathMTU) == 1350, "packet size safe -> 1350")
check(!m.config.bool(K.dnsBoost) && !m.config.bool(K.borrow) && m.config.bool(K.share), "flags kept")
check(m.config.string(K.teamKey) == "tk" && m.config.string(K.deviceName) == "Jeff 15", "team")
check(m.config.list(K.peers) == ["192.168.42.1"], "peers")

// 8. A profile built from settings has them all.
let rendered = ProfileCodec.render(h.config)
let rr = ProfileCodec.parse(rendered)
check(h.config.values.allSatisfy { rr.config.values[$0.key] == $0.value }, "render keeps every value")
check(ProfileKeys.all.allSatisfy { rr.config.string($0.id) == h.config.string($0.id) }, "render: same effective settings")
check(rr.config.exits.map { $0.name } == h.config.exits.map { $0.name }, "render keeps locations")
check(rr.diagnostics.filter { $0.isError }.isEmpty, "rendered profile is clean")

// 9. Every key's default passes its own check.
for key in ProfileKeys.all {
    if let v = key.defaultValue { check(key.problem(v) == nil, "default of \(key.id) is valid") }
}

// 10. A profile from a link keeps this phone's locations, team key and name.
let remote = """
#!MANAGED-CONFIG https://example.com/b.conf interval=86400
[General]
location =
scheduler-typo = 1
[Engine]
scheduler = minrtt
[Lines]
team-key =
device-name =
[Location]
# none here
"""
let localText = hand   // has Miami and Japan, location = Japan, team-key "abc def"
let merged = ProfileCodec.keepLocal(remote: remote, local: localText)
let mg = ProfileCodec.parse(merged)
check(mg.config.string(K.scheduler) == "minrtt", "the link's settings win")
check(mg.config.exits.map { $0.name } == ["Miami", "Japan"], "local locations kept: \(mg.config.exits.map { $0.name })")
check(mg.config.currentExit?.name == "Japan", "local location choice kept")
check(mg.config.string(K.teamKey) == "abc def", "local team key kept")
check(mg.managed?.url.absoluteString == "https://example.com/b.conf", "managed header kept")
let withOwn = ProfileCodec.keepLocal(remote: hand, local: template)
check(ProfileCodec.parse(withOwn).config.exits.count == 2, "a link with its own locations keeps them")

// 11. The profile published in the repo reads clean and matches the defaults.
// Faxe Tun: Bond Tun by default. Faxe Tun turns the TCP lane on (raw becomes
// auto) and sends its size to the tunnel, at most 4064 on the iPhone; through
// your server it runs as Bond Tun.
func tunnelConfig(_ engine: String, relayed: Bool = false) -> [String: Any] {
    let c = ProfileCodec.parse("[Engine]\n\(engine)\n").config
    return c.providerConfiguration(for: Exit(name: "Home", host: "192.0.2.1", key: "k", relayed: relayed ? true : nil))
}
let bondTun = tunnelConfig("")
check(EngineTuning(providerConfiguration: bondTun).faxeMTU == nil, "Bond Tun by default")
check(HybridSettings(providerConfiguration: bondTun)?.enabled == false, "TCP lane off by default")
// dead-after: seconds of silence before the connection counts as dead. Left
// out, 20 s; 20 to 120 (keepalives go every 15 s).
check(EngineTuning(providerConfiguration: bondTun).deadAfterSec == 20, "dead-after left out: 20 s, so a carrier address change doesn't leave the phone dead for 2 minutes")
check(EngineTuning(providerConfiguration: tunnelConfig("dead-after = 20")).deadAfterSec == 20, "dead-after = 20")
check(EngineTuning(providerConfiguration: tunnelConfig("dead-after = 5")).deadAfterSec == 5,
      "dead-after = 5 is used as typed")
let deadFive = ProfileCodec.parse("[Engine]\ndead-after = 5\n").diagnostics
check(!deadFive.contains { $0.isError } && deadFive.contains { !$0.isError },
      "dead-after = 5 is flagged as unusual, not refused: \(deadFive)")
// call-line: the line a SIP call runs on. Left out, the phone's own cellular.
check(EngineTuning(providerConfiguration: bondTun).callLine == 1, "calls run on the phone's own cellular")
for (name, code) in [("auto", 0), ("cellular", 1), ("wifi", 2), ("borrowed", 3), ("off", 4)] {
    check(EngineTuning(providerConfiguration: tunnelConfig("[Lines]\ncall-line = \(name)")).callLine == code, "call-line = \(name)")
}
// The off switches: on unless set, and a profile update from a link keeps this phone's choice.
check(EngineTuning(providerConfiguration: bondTun).rescueUploads && EngineTuning(providerConfiguration: bondTun).thinConfirmations,
      "rescue-uploads and thin-confirmations are on")
check(!EngineTuning(providerConfiguration: tunnelConfig("rescue-uploads = false")).rescueUploads, "rescue-uploads = false")
check(!EngineTuning(providerConfiguration: tunnelConfig("thin-confirmations = false")).thinConfirmations, "thin-confirmations = false")
let keptOff = ProfileCodec.parse(ProfileCodec.keepLocal(
    remote: "[Engine]\nscheduler = minrtt\n",
    local: "[Engine]\nrescue-uploads = false\nthin-confirmations = false\n[Lines]\nbluetooth = off\ncall-line = off\n")).config
check(keptOff.values[K.rescueUploads] == "false" && keptOff.values[K.thinConfirmations] == "false"
      && keptOff.values[K.bluetooth] == "off" && keptOff.values[K.callLine] == "off",
      "what was switched off on this phone stays off when the profile updates")
check(!ProfileCodec.parse(template).config.bool(K.wifiAware), "the Wi-Fi Aware test is off by default")
check(ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[Engine]\nscheduler = minrtt\n",
                                                local: "[Lines]\nwifi-aware = true\n")).config.bool(K.wifiAware),
      "the Wi-Fi Aware test stays on when the profile updates")
check(BondtunTunnelConfig(providerConfiguration: tunnelConfig("")).awareLines == nil, "lines over Wi-Fi Aware are off by default")
let awareOn = ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[Engine]\nscheduler = minrtt\n",
                                                        local: "[Lines]\nwifi-aware-lines = connect\n")).config
check(awareOn.string(K.awareLines) == "connect", "what this device does over Wi-Fi Aware stays when the profile updates")
var awareWire: [String: Any] = [:]
var awareConfig = BondtunTunnelConfig()
awareConfig.awareLines = .answer
awareConfig.merged(into: &awareWire)
check(BondtunTunnelConfig(providerConfiguration: awareWire).awareLines == .answer, "the tunnel gets what this device does over Wi-Fi Aware")
let faxeTun = tunnelConfig("mode = faxe-tun")
check(EngineTuning(providerConfiguration: faxeTun).faxeMTU == 4064, "Faxe Tun: the iPhone's 4064")
check(HybridSettings(providerConfiguration: faxeTun)?.enabled == true, "Faxe Tun turns the TCP lane on")
check(EngineTuning(providerConfiguration: tunnelConfig("mode = faxe-tun\nfaxe-mtu = 3000")).faxeMTU == 3000,
      "faxe-mtu 3000")
check(EngineTuning(providerConfiguration: tunnelConfig("mode = faxe-tun\nfaxe-mtu = 9000")).faxeMTU == 9000,
      "faxe-mtu 9000 is sent as typed (iOS decides)")
check(HybridSettings(providerConfiguration: tunnelConfig("mode = faxe-tun\ntcp-lane-mode = raw"))?.tcpMode
      == HybridSettings.modeAuto, "raw becomes auto in Faxe Tun")
let relayedFaxe = tunnelConfig("mode = faxe-tun", relayed: true)
check(EngineTuning(providerConfiguration: relayedFaxe).faxeMTU == nil, "through your server: Bond Tun")
check(HybridSettings(providerConfiguration: relayedFaxe)?.enabled == false, "through your server: no TCP lane")
let badFaxe = ProfileCodec.parse("[Engine]\nmode = turbo\nfaxe-mtu = 100\n")
check(badFaxe.diagnostics.filter { $0.isError }.map { $0.line } == [2], "mode checked: \(badFaxe.diagnostics)")
check(badFaxe.diagnostics.filter { !$0.isError && $0.line > 0 }.map { $0.line } == [3], "faxe-mtu 100 flagged, still used: \(badFaxe.diagnostics)")
let keptFaxe = ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[Engine]\nscheduler = minrtt\n",
                                                         local: "[Engine]\nmode = faxe-tun\nfaxe-mtu = 3000\n")).config
check(keptFaxe.string(K.mode) == "faxe-tun" && keptFaxe.string(K.faxeMTU) == "3000",
      "a profile from a link that leaves Faxe Tun out keeps this phone's")
check(keptFaxe.string(K.scheduler) == "minrtt", "the link's other settings still apply")
let keptHold = ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[Engine]\nscheduler = minrtt\n",
                                                         local: "[Engine]\nhold-limit = 8\nmemory-guard = 0\n")).config
check(keptHold.string(K.holdLimit) == "8" && keptHold.string(K.memoryGuard) == "0",
      "a profile from a link that leaves hold-limit and memory-guard out keeps this phone's")

// Hold limit and memory guard: the iPhone holds 16 MB of upload packets by
// default (stock ~35 MB with a 50 MB ceiling) and guards at 44 MB.
let holdDefault = EngineTuning(providerConfiguration: tunnelConfig(""))
check(holdDefault.holdLimitMB == 16, "hold-limit 16 MB on the iPhone: \(String(describing: holdDefault.holdLimitMB))")
check(holdDefault.memoryGuardMB == 44, "memory-guard 44 MB: \(String(describing: holdDefault.memoryGuardMB))")
check(EngineTuning.heldPackets(megabytes: 16) == 7626, "16 MB holds 7626 packets: \(EngineTuning.heldPackets(megabytes: 16))")
let holdSet = EngineTuning(providerConfiguration: tunnelConfig("hold-limit = 8\nmemory-guard = 0"))
check(holdSet.holdLimitMB == 8 && holdSet.memoryGuardMB == 0, "hold-limit 8, memory-guard off")
let badHold = ProfileCodec.parse("[Engine]\nhold-limit = 1\nmemory-guard = 60\n")
check(badHold.diagnostics.filter { $0.isError }.isEmpty
      && badHold.diagnostics.filter { !$0.isError && $0.line > 0 }.map { $0.line } == [2, 3],
      "hold-limit 1 and memory-guard 60 flagged, not refused: \(badHold.diagnostics)")
let bigGuard = EngineTuning(providerConfiguration: tunnelConfig("hold-limit = 1\nmemory-guard = 60"))
check(bigGuard.holdLimitMB == 1 && bigGuard.memoryGuardMB == 60, "unusual hold-limit and memory-guard used as typed")

// The guard pauses reading only while memory is at the guard and climbing,
// so held memory that iOS keeps (and reuses) never blocks reading for good.
var guardOff = MemoryGuard(limitMB: 0)
check(guardOff.delay(nowMB: 49) == 0, "guard off never pauses")
var memGuard = MemoryGuard(limitMB: 44)
check(memGuard.delay(nowMB: 30) == 0, "below the guard: read")
check(memGuard.delay(nowMB: 44.5) > 0, "at the guard: pause")
check(memGuard.delay(nowMB: 45.5) > 0, "still climbing: pause again")
check(memGuard.delay(nowMB: 45.6) == 0, "steady at the guard: read")
check(memGuard.delay(nowMB: 46.5) > 0, "climbing again: pause")
check(memGuard.delay(nowMB: 40) == 0, "back under: read")
check(memGuard.pauses == 3 && memGuard.peakMB == 46.5, "counts pauses and the peak: \(memGuard.pauses) \(memGuard.peakMB)")

// BBR2 and BBR numbers: every number the engine takes (tools/engine/cc_knobs.tsv)
// is a key in [BBR2] or [BBR] with the same range; the 8 pacing gains are one list.
if let tsv = try? String(contentsOfFile: "tools/engine/cc_knobs.tsv", encoding: .utf8) {
    var seen = 0
    for line in tsv.split(separator: "\n") where !line.hasPrefix("#") {
        let f = line.split(separator: "\t").map(String.init)
        guard f.count == 7, let lo = Double(f[5]), let hi = Double(f[6]) else { continue }
        seen += 1
        let section = f[0] == "bbr2" ? "bbr2" : "bbr"
        let name = f[1].hasPrefix("pacing-gain-") ? "pacing-gains" : f[1]
        guard let key = ProfileKeys.byID["\(section).\(name)"] else {
            check(false, "no key for the engine's \(f[0]) \(f[1])")
            continue
        }
        check(key.defaultValue == nil, "\(key.id): no preset, the protocol's own when unset")
        switch key.kind {
        case .decimal(let r): check(r.lowerBound == lo && r.upperBound == hi, "\(key.id) range \(r)")
        case .decimals(let n, let r): check(n == 8 && r.lowerBound == lo && r.upperBound == hi, "\(key.id) list")
        case .int(let r, _): check(Double(r.lowerBound) == lo && Double(r.upperBound) == hi, "\(key.id) range \(r)")
        case .bool: check(lo == 0 && hi == 1, "\(key.id) on or off")
        default: check(false, "\(key.id): unexpected kind")
        }
    }
    check(seen == 84, "the engine's 84 numbers: \(seen)")
    check(ProfileKeys.keys(in: "BBR2").count == 42 && ProfileKeys.keys(in: "BBR").count == 28,
          "42 BBR2 keys and 28 BBR keys")
} else {
    check(false, "tools/engine/cc_knobs.tsv is missing")
}
func ccConfig(_ text: String) -> [String: Any] {
    ProfileCodec.parse(text).config.providerConfiguration(for: Exit(name: "Home", host: "192.0.2.1", key: "k"))
}
check(EngineTuning(providerConfiguration: ccConfig("")).ccValues.isEmpty, "nothing set: the protocol's numbers")
let ccSet = EngineTuning(providerConfiguration: ccConfig(
    "[BBR2]\nloss-threshold = 10\npacing-gains = 1.5, 0.75, 1, 1, 1.1, 1, 1, 1\nextra-ack-in-startup = false\n[BBR]\ncwnd-gain = 3\n")).ccValues
check(ccSet["bbr2.loss-threshold"] == 10 && ccSet["bbr2.pacing-gain-1"] == 1.5 && ccSet["bbr2.pacing-gain-8"] == 1
      && ccSet["bbr2.extra-ack-in-startup"] == 0 && ccSet["bbr.cwnd-gain"] == 3 && ccSet.count == 11,
      "set numbers reach the tunnel: \(ccSet)")
let badCC = ProfileCodec.parse("[BBR2]\nloss-threshold = 200\npacing-gains = 1, 2\nstartup-gain = fast\n")
check(badCC.diagnostics.filter { $0.isError }.map { $0.line } == [3, 4], "BBR2: wrong count and words refused: \(badCC.diagnostics)")
check(badCC.diagnostics.filter { !$0.isError && $0.line > 0 }.map { $0.line } == [2], "loss-threshold 200 flagged, still sent: \(badCC.diagnostics)")
check(ProfileKey(section: "BBR2", name: "x", kind: .decimal(0.1...10), defaultValue: nil, note: "").problem("2.885") == nil,
      "decimals accepted")
let keptCC = ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[Engine]\nscheduler = minrtt\n",
                                                       local: "[BBR2]\nloss-threshold = 12\n[BBR]\ncwnd-gain = 3\n")).config
check(keptCC.string("bbr2.loss-threshold") == "12" && keptCC.string("bbr.cwnd-gain") == "3",
      "a profile from a link keeps this phone's BBR2 and BBR numbers")

// Upload limit and follow-%: with the download limit, in plain view at the top of Engine.
let limitIDs = [K.downloadLimit, K.uploadLimit, K.followPercent, K.followWindow, K.followStart, K.uploadBurst]
check(ProfileKeys.keys(in: "Engine").prefix(6).map(\.id) == limitIDs, "the limits at the top of Engine")
check(limitIDs.allSatisfy { ProfileKeys.byID[$0]?.advanced == false }, "the limits in plain view")
let limitsOff = EngineTuning(providerConfiguration: tunnelConfig(""))
check(limitsOff.uploadLimitBps == nil && limitsOff.followPercent == nil, "no upload limit or follow unless set")
check(limitsOff.followWindowMs == 1000 && limitsOff.followStartBps == 10_000_000 && limitsOff.uploadBurstBytes == 64 * 1024,
      "follow's window, start and the burst default: \(limitsOff)")
let limitsSet = EngineTuning(providerConfiguration: tunnelConfig(
    "upload-limit-mbps = 18\nfollow-percent = 125\nfollow-window-ms = 500\nfollow-start-mbps = 20\nupload-burst-kb = 32"))
check(limitsSet.uploadLimitBps == 18_000_000 && limitsSet.followPercent == 125 && limitsSet.followWindowMs == 500
      && limitsSet.followStartBps == 20_000_000 && limitsSet.uploadBurstBytes == 32 * 1024, "limits reach the tunnel")
check(EngineTuning(providerConfiguration: tunnelConfig("upload-limit-mbps = 0\nfollow-percent = 0")).uploadLimitBps == nil,
      "0: no upload limit")
let badLimits = ProfileCodec.parse("[Engine]\nupload-limit-mbps = -1\nfollow-percent = 2000\nfollow-window-ms = 50\n")
check(badLimits.diagnostics.filter { $0.isError }.isEmpty
      && badLimits.diagnostics.filter { !$0.isError && $0.line > 0 }.map { $0.line } == [2, 3, 4],
      "unusual limits flagged, not refused: \(badLimits.diagnostics)")
check(EngineTuning(providerConfiguration: tunnelConfig("upload-limit-mbps = -1")).uploadLimitBps == nil,
      "a negative upload limit is no limit, not a crash")
check(EngineTuning.times(Int.max, 1024) == Int.max && EngineTuning.rate(-5, times: 1_000_000) == 0
      && EngineTuning.rate(Int.max, times: 1_000_000) == UInt64.max, "huge or negative numbers never crash the math")

// Test mode: settings tried live on the running tunnel over the profile's own, not saved.
let liveBase = ProfileCodec.parse("[Engine]\ncongestion = bbr2\nupload-limit-mbps = 20\n[BBR2]\ncwnd-gain = 3\n").config
let tried = TestModeMessage.live(liveBase, trying: ["bbr2.loss-threshold": "10", "engine.follow-percent": "125"])
check(tried.cc["bbr2.loss-threshold"] == 10 && tried.cc["bbr2.cwnd-gain"] == 3, "tried numbers over the profile's: \(tried.cc)")
check(tried.uploadLimitBps == 20_000_000 && tried.followPercent == 125, "limits: the profile's and the tried")
let undone = TestModeMessage.live(liveBase, trying: [:])
check(undone.cc == ["bbr2.cwnd-gain": 3] && undone.followPercent == 0 && undone.uploadLimitBps == 20_000_000,
      "undo: the profile's own")
check(TestModeMessage.live(liveBase, trying: ["bbr2.loss-threshold": "500"]).cc["bbr2.loss-threshold"] == 500,
      "a value outside the usual range is still tried")
check(TestModeMessage.live(liveBase, trying: ["bbr2.loss-threshold": "lots"]).cc["bbr2.loss-threshold"] == nil,
      "a word is not tried")
check(TestModeMessage.decode(tried.encode()) == tried, "a test message goes to the tunnel and back")
check(TestModeMessage.decode(SnapshotRequest.encode(cursor: (sinceSeq: 1, bootId: 2))) == nil
      && TestModeMessage.decode(Data()) == nil, "a snapshot request is not a test")
check(SnapshotRequest.decode(tried.encode()) == nil, "a test is not a snapshot request")

if let published = try? String(contentsOfFile: "profiles/Bondtun.conf", encoding: .utf8) {
    let pp = ProfileCodec.parse(published)
    check(pp.diagnostics.filter { $0.isError }.isEmpty, "published profile is clean: \(pp.diagnostics)")
    check(pp.managed?.url.absoluteString.hasSuffix("/profiles/Bondtun.conf") == true, "published profile updates itself")
    check(pp.config.exits.isEmpty && pp.config.string(K.teamKey).isEmpty, "published profile holds no keys")
    let tp = ProfileCodec.parse(template).config
    for key in ProfileKeys.all {
        check(pp.config.string(key.id) == tp.string(key.id), "published \(key.id) matches the default")
    }
} else {
    check(false, "profiles/Bondtun.conf is missing")
}

// A line dropped for refused sends (PathBinder) comes back after a second,
// then after twice the last wait, up to a minute, while it keeps being dropped
// soon after coming back; a minute fine resets it.
var hold = RefusedHold()
check(hold.allows(0), "a line never dropped can be added")
check(hold.dropped(at: 10_000) == 1000, "first drop: back in 1 s")
check(!hold.allows(10_999) && hold.allows(11_000), "added back after 1 s")
check(hold.dropped(at: 12_000) == 2000, "dropped again soon after: 2 s")
check(hold.dropped(at: 15_000) == 4000, "and again: 4 s")
var longestWait: UInt64 = 0
for _ in 0..<10 { longestWait = hold.dropped(at: hold.until + 1) }
check(longestWait == 60_000, "never more than a minute: \(longestWait)")
check(hold.dropped(at: hold.until + 60_000) == 1000, "a minute fine after coming back: 1 s again")

// A borrowed line that goes laggy (LagBench) is benched after 5 s at least the
// limit and 3x the best other line, never while no other line is good, never
// in its first 5 s; 30 s out, doubling up to 5 min while it keeps going bad.
var lag = LagBench(limitMs: 1000)
check(!lag.isLaggy(srttMs: 900, bestOtherMs: 60), "under the limit: fine")
check(lag.isLaggy(srttMs: 1500, bestOtherMs: 60), "over the limit and 3x the best: laggy")
check(!lag.isLaggy(srttMs: 1500, bestOtherMs: 600), "the best other line is slow too (under 3x): fine")
check(!lag.isLaggy(srttMs: 3000, bestOtherMs: 1200), "every line over the limit: nothing benched")
check(!lag.isLaggy(srttMs: 3000, bestOtherMs: nil), "the only line: never benched")
check(!LagBench(limitMs: 0).isLaggy(srttMs: 9000, bestOtherMs: 40), "limit 0: never")
check(!lag.isLaggy(srttMs: 2500, bestOtherMs: 60, wifiMs: 2200),
      "own Wi-Fi line as slow (the lender's hotspot filling up): not benched")
check(lag.isLaggy(srttMs: 2500, bestOtherMs: 60, wifiMs: 40), "own Wi-Fi line fast, borrowed line slow: laggy")
var busyPipe = LagBench(limitMs: 1000)
check(!busyPipe.check(now: 10_000, age: 10_000, srttMs: 2000, bestOtherMs: 50, wifiMs: 1800)
      && !busyPipe.check(now: 20_000, age: 20_000, srttMs: 2000, bestOtherMs: 50, wifiMs: 1800),
      "a busy shared pipe never benches the borrowed line")
check(!lag.check(now: 1000, age: 1000, srttMs: 2000, bestOtherMs: 50), "first 5 s after adding don't count")
check(!lag.check(now: 10_000, age: 10_000, srttMs: 2000, bestOtherMs: 50), "laggy: not benched at once")
check(!lag.check(now: 14_000, age: 14_000, srttMs: 2000, bestOtherMs: 50), "4 s laggy: not yet")
check(!lag.check(now: 15_000, age: 15_000, srttMs: 80, bestOtherMs: 50), "recovered: the clock restarts")
check(!lag.check(now: 16_000, age: 16_000, srttMs: 2000, bestOtherMs: 50), "laggy again")
check(lag.check(now: 21_000, age: 21_000, srttMs: 2000, bestOtherMs: 50), "5 s laggy: benched")
check(lag.benched(at: 21_000) == 30_000, "first bench: 30 s")
check(!lag.allows(50_999) && lag.allows(51_000), "back after 30 s")
check(lag.benched(at: 60_000) == 60_000, "benched again soon after: 60 s")
var longestBench: UInt64 = 0
for _ in 0..<10 { longestBench = lag.benched(at: lag.until + 1) }
check(longestBench == 300_000, "never more than 5 min: \(longestBench)")
check(lag.benched(at: lag.until + 300_000) == 30_000, "5 min fine after coming back: 30 s again")

// Server down (profile go-direct-after): after that long reasserting, the
// tunnel's settings give up the routes so traffic goes direct; when the
// server is back the tunnel's settings come back. Never with the kill switch.
typealias Co = TunnelSessionCoordinator<Int>
var co = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: true)
_ = co.handle(.configReady(1)); _ = co.handle(.settingsApplied(nil))
check(co.handle(.fallbackDue) == [], "connected: nothing to fall back from")
check(co.handle(.closed(reason: -10)) == [.enterReasserting], "server lost: reasserting")
check(co.handle(.fallbackDue) == [.applyDirect] && co.direct, "still lost at go-direct-after: traffic goes direct")
check(co.handle(.fallbackDue) == [], "once")
check(co.handle(.directApplied(nil)) == [] && co.direct, "direct in place")
check(co.handle(.configReady(2)) == [.applySettings(2)], "server back: the tunnel's settings again")
check(co.handle(.settingsApplied(nil)) == [.tunActive, .exitReasserting] && !co.direct, "back in the tunnel")
// the server comes back while the direct settings are being applied: the tunnel's go on right after
_ = co.handle(.closed(reason: -10))
_ = co.handle(.fallbackDue)
check(co.handle(.configReady(3)) == [], "config waits for the direct apply")
check(co.handle(.directApplied(nil)) == [.applySettings(3)], "then the tunnel's settings")
check(co.handle(.settingsApplied(nil)) == [.tunActive, .exitReasserting] && !co.direct, "back in the tunnel")
// a direct apply iOS refused: still waiting for the tunnel, not direct, not ended
_ = co.handle(.closed(reason: -10))
_ = co.handle(.fallbackDue)
check(co.handle(.directApplied(NSError(domain: "t", code: 1))) == [] && !co.direct && co.phase == .reasserting,
      "a refused direct apply leaves the session waiting")
// a reconnect's settings still being applied when the fallback is due: not now
var busy = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: true)
_ = busy.handle(.configReady(1)); _ = busy.handle(.settingsApplied(nil))
_ = busy.handle(.closed(reason: -10))
_ = busy.handle(.configReady(2))
check(busy.handle(.fallbackDue) == [], "an apply in flight: no direct now")
var held = Co(reconnectEnabled: true, holdOnFailure: true, goDirect: false)
_ = held.handle(.configReady(1)); _ = held.handle(.settingsApplied(nil))
_ = held.handle(.closed(reason: -10))
check(held.handle(.fallbackDue) == [] && !held.direct, "kill switch or no go-direct-after: never direct")
// A dead first line (joined to a hotspot whose phone lost its data) must not
// fail the start: the core moves the handshake to the next line, so the
// start waits for it, however long. Not for a refusal (-6, -4, -5),
// and never when the session doesn't reconnect.
var st = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: false)
check(st.handle(.closed(reason: -10)) == [] && st.phase == .starting, "first line dead: keep starting on the next")
check(st.handle(.closed(reason: -10)) == [] && st.handle(.closed(reason: -10)) == [], "and the next")
check(st.handle(.closed(reason: -10)) == [] && st.phase == .starting, "every line tried: keeps going round them")
for _ in 0..<20 { _ = st.handle(.closed(reason: -10)) }
check(st.phase == .starting && st.startCloses == 24, "never gives up on a line that doesn't answer")
var st2 = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: false)
_ = st2.handle(.closed(reason: -10))
check(st2.handle(.configReady(1)) == [.applySettings(1)], "the next line connects: its settings")
check(st2.handle(.settingsApplied(nil)) == [.tunActive, .resumeStart] && st2.phase == .established, "started")
var st3 = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: false)
check(st3.handle(.closed(reason: -6)) == [.failStart(.core(-6))], "server refused: fails at once")
var st4 = Co(reconnectEnabled: false, holdOnFailure: false, goDirect: false)
check(st4.handle(.closed(reason: -10)) == [.failStart(.core(-10))], "no reconnects: fails at once")
var st5 = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: false)
_ = st5.handle(.configReady(1))
check(st5.handle(.closed(reason: -10)) == [], "dies while its settings go on: keep starting")
check(st5.handle(.settingsApplied(nil)) == [] && st5.phase == .starting, "the dead connection's settings don't count")
check(st5.handle(.configReady(2)) == [.applySettings(2)], "the next connection's do")
check(st5.handle(.settingsApplied(nil)) == [.tunActive, .resumeStart], "started")

// Connect On Demand holds every app's traffic until a start is done, so a
// start the server never answers goes direct too, and counts as done.
var od = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: true)
_ = od.handle(.closed(reason: -10))
check(od.handle(.fallbackDue) == [.applyDirect], "no answer to a start for go-direct-after: direct")
check(od.handle(.closed(reason: -10)) == [] && od.phase == .starting, "still no answer meanwhile")
check(od.handle(.directApplied(nil)) == [.startDirect] && od.direct && od.phase == .reasserting,
      "direct in place: the start is done, reconnecting")
check(od.handle(.closed(reason: -10)) == [] && od.handle(.fallbackDue) == [], "keeps trying, once is enough")
check(od.handle(.configReady(1)) == [.applySettings(1)], "server up: the tunnel's settings")
check(od.handle(.settingsApplied(nil)) == [.tunActive, .exitReasserting] && !od.direct, "in the tunnel")
// the server answers while the direct settings go in: a normal start
var od2 = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: true)
_ = od2.handle(.fallbackDue)
_ = od2.handle(.configReady(1))
check(od2.handle(.directApplied(nil)) == [.applySettings(1)], "answered during the direct apply: the tunnel's settings")
check(od2.handle(.settingsApplied(nil)) == [.tunActive, .resumeStart] && !od2.direct, "started normally")
// iOS refused the direct settings: still starting, and asked again
var od3 = Co(reconnectEnabled: true, holdOnFailure: false, goDirect: true)
_ = od3.handle(.fallbackDue)
check(od3.handle(.directApplied(NSError(domain: "t", code: 1))) == [] && od3.phase == .starting, "refused: still starting")
check(od3.handle(.fallbackDue) == [.applyDirect], "asked again")
var od4 = Co(reconnectEnabled: true, holdOnFailure: true, goDirect: false)
check(od4.handle(.fallbackDue) == [], "kill switch: a start never goes direct")

// Stay connected (on-demand): on by default. "false" written by an older
// build was its default, not a choice; one made since stays, also across
// updates from a link.
check(ProfileCodec.parse("[General]\n").config.systemOptions.onDemand, "on-demand on by default")
let oldDefault = "[General]\n# a note\non-demand = false\nipv6 = true\n"
let freed = ProfileCodec.dropOldOnDemandDefault(oldDefault)
check(ProfileCodec.parse(freed).config.bool(K.onDemand) && ProfileCodec.parse(freed).config.bool(K.ipv6),
      "the old default goes, the rest stays: \(freed)")
check(ProfileCodec.dropOldOnDemandDefault("[General]\non-demand = true\n") == "[General]\non-demand = true\n", "on stays on")
check(!ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[General]\n", local: "[General]\non-demand = false\n"))
        .config.bool(K.onDemand), "switched off here: a link update keeps it off")

// The tunnel's own log of drops.
do {
    var l = TunnelLog()
    l.start(byYou: true, at: 1000, boot: 10)
    l.alive(at: 1030, memoryMB: 47.4)
    l.start(byYou: false, at: 1100, boot: 11)
    check(l.events.map(\.kind) == [.started, .killed, .started], "no stop before a start: iOS ended it")
    check(l.events[1].at == 1030 && l.events[1].detail.contains("47 MB"), "when it was last alive, and its memory: \(l.events[1])")
    l.start(byYou: false, at: 5000, boot: 4000)
    check(l.events.suffix(2).map(\.kind) == [.phoneRestarted, .started], "a new boot time: the device restarted")
    l.end(.stopped, "x", at: 5100)
    l.alive(at: 5200, memoryMB: 1)
    l.start(byYou: true, at: 6000, boot: 4000)
    check(l.events.suffix(2).map(\.kind) == [.stopped, .started], "stopped in order: nothing to explain")
    for i in 0..<100 { l.add(.serverLost, at: Double(i)) }
    check(l.events.count == TunnelLog.maxEvents && l.events.last?.at == 99, "keeps the newest")
}

func protection(_ general: String) -> ProtectionSettings {
    ProtectionSettings(providerConfiguration: ProfileCodec.parse("[General]\n\(general)\n").config
        .providerConfiguration(for: Exit(name: "Home", host: "192.0.2.1", key: "k")))
}
check(protection("").goDirectAfterSec == 15, "go-direct-after left out: 15 s, so a dead server never blackholes the phone")
check(protection("go-direct-after = 30").goDirectAfterSec == 30, "go-direct-after = 30")
check(protection("go-direct-after = 30\nkill-switch = true").goDirectAfterSec == 0,
      "the kill switch wins: never direct")

// A line follows its interface (PathBinder): with two eSIMs, iOS moves data
// from one SIM's interface to the other's (pdp_ip0 → pdp_ip1). The line must
// move with it at once, not stay tied to the old SIM until its sends fail.
check(LineBinding.step(bound: nil, available: []) == .keep, "nothing bound, nothing up: nothing to do")
check(LineBinding.step(bound: nil, available: ["pdp_ip0"]) == .add, "a line comes up: add it")
check(LineBinding.step(bound: "pdp_ip0", available: []) == .remove, "the line went away: remove it")
check(LineBinding.step(bound: "pdp_ip0", available: ["pdp_ip0"]) == .keep, "same interface: keep it")
check(LineBinding.step(bound: "pdp_ip0", available: ["pdp_ip1"]) == .move, "data moved to the other eSIM: move")
check(LineBinding.step(bound: "pdp_ip0", available: ["pdp_ip1", "pdp_ip0"]) == .keep,
      "still listed (another listed first): keep it, no flapping between the two")

// The super network: the hub's list, where to ask for lines, and the app's
// message to the tunnel (never taken for a test or a snapshot request).
let hubJSON = """
{"devices":[{"id":"android-1","name":"S26","platform":"android","ip":"10.8.0.3","online":true,"seen":4,
  "lan":[{"ip":"192.168.43.1","prefix":24,"if":"swlan0"},{"ip":"192.168.1.20","prefix":24,"if":"wlan0"}],"lines":["T-Mobile"],"sharing":true},
 {"id":"ios-me","name":"iPhone","platform":"ios","ip":"10.8.0.2","online":true,"seen":1,
  "lan":[{"ip":"192.168.43.7","prefix":24,"if":"en0"}],"lines":["Cellular"],"sharing":true},
 {"id":"ipad-1","name":"iPad","platform":"ipados","ip":"10.8.0.4","online":false,"seen":900,
  "lan":[{"ip":"192.168.1.30","prefix":24}],"lines":[],"sharing":true},
 {"id":"ios-2","name":"iPhone 2","platform":"ios","ip":"10.8.0.5","online":true,"seen":2,
  "lan":[{"ip":"192.168.1.20","prefix":24}],"lines":[],"sharing":false}]}
"""
struct HubList: Decodable { let devices: [NetDevice] }
let hub = (try? JSONDecoder().decode(HubList.self, from: Data(hubJSON.utf8)))?.devices ?? []
check(hub.count == 4 && hub[0].lan[0].iface == "swlan0", "the hub's list reads, \"if\" included")
check(SuperNetwork.lenderAddresses(hub, me: "ios-me") == ["192.168.43.1", "192.168.1.20"],
      "ask the online devices that share, not this one, each address once")
check(SuperNetwork.prefixLength(netmask: 0xFFFF_FF00) == 24 && SuperNetwork.prefixLength(netmask: 0xFFFF_FFFF) == 32
      && SuperNetwork.prefixLength(netmask: 0) == 0 && SuperNetwork.prefixLength(netmask: 0xFF00_FF00) == nil,
      "netmask → prefix, and a mask that isn't one refused")
let peersMsg = NetworkPeersMessage(addresses: ["192.168.43.1"])
check(NetworkPeersMessage.decode(peersMsg.encode()) == peersMsg, "the peers message goes to the tunnel and back")
check(TestModeMessage.decode(peersMsg.encode()) == nil && NetworkPeersMessage.decode(tried.encode()) == nil,
      "a peers message is not a test, nor a test a peers message")
check(NetworkPeersMessage.decode(SnapshotRequest.encode(cursor: (sinceSeq: 1, bootId: 2))) == nil,
      "a snapshot request is not a peers message")
let helloJSON = (try? JSONEncoder().encode(NetHello(id: "ios-me", name: "iPhone", platform: "ios",
                                                    lan: [NetLan(ip: "192.168.43.7", prefix: 24, iface: "en0")],
                                                    lines: ["Cellular"], sharing: false)))
    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
check(helloJSON.contains("\"if\":\"en0\"") && helloJSON.contains("\"sharing\":false"), "the hello says what the hub reads")

// The hello's line list: the tick thread writes it, the hello loop reads it
// from another thread, right away (it used to read before the write ran,
// so every hello said 0 lines).
let names = LockedValue<[String]>([])
DispatchQueue.global().sync { names.value = ["Cellular", "S26 cell"] }
check(names.value == ["Cellular", "S26 cell"], "a line list written on one thread is read on another at once")

// A hello round: a try that doesn't reach the agent is tried again.
final class HelloScript: @unchecked Sendable {
    var answers: [String?]
    var calls = 0
    var pauses = 0
    init(_ a: [String?]) { answers = a }
    func attempt() async -> String? { defer { calls += 1 }; return answers[calls] }
    func pause() async { pauses += 1 }
}
final class HelloOut: @unchecked Sendable { var value: String?? }
func runHello(_ s: HelloScript) -> String? {
    let out = HelloOut()
    let done = DispatchSemaphore(value: 0)
    Task {
        out.value = await HelloRound.run(pause: { await s.pause() }, attempt: { await s.attempt() })
        done.signal()
    }
    done.wait()
    return out.value ?? nil
}
let firstTime = HelloScript(["ok"])
check(runHello(firstTime) == "ok" && firstTime.calls == 1 && firstTime.pauses == 0, "an answer the first time is the round")
let third = HelloScript([nil, nil, "ok"])
check(runHello(third) == "ok" && third.calls == 3 && third.pauses == 2, "lost tries are tried again, with a gap before each")
let lostRound = HelloScript([nil, nil, nil, "never asked"])
check(runHello(lostRound) == nil && lostRound.calls == HelloRound.tries, "three lost tries are a miss")
// the agent's ONLINE_S = 45: the last try of the next round still lands inside it
check(Double(HelloRound.tries) * HelloRound.tryTimeout + Double(HelloRound.tries - 1) * HelloRound.gap
      + HelloRound.every < 45, "a whole lost round plus the next one fits the server's 45 s")
check(HelloRound.wait(elapsed: 4) == HelloRound.every - 4 && HelloRound.wait(elapsed: HelloRound.every + 3) == 0,
      "rounds keep a 15 s rhythm from the start of the last one")

// Live speeds (LineRates): two lines with the same name are still two lines.
// Two devices both named S26 each lent a line called "S26 cell"; measured by
// name, one was read against the other's counts and showed its whole total
// as one second's speed.
func snapLine(_ name: String, _ handle: Int64?, rx: UInt64, tx: UInt64 = 0) -> LineSnapshot {
    LineSnapshot(name: name, kind: "shared", status: 1, srttMs: 90, txBytes: tx, rxBytes: rx, handle: handle)
}
let twoBefore = LineRates.counts([snapLine("S26 cell", 1, rx: 100_000_000, tx: 2_000_000),
                                  snapLine("S26 cell", 2, rx: 5_000_000, tx: 1_000_000)])
let busyLine = LineRates.rate(snapLine("S26 cell", 1, rx: 101_000_000, tx: 2_125_000), before: twoBefore, dt: 1)
let idleLine = LineRates.rate(snapLine("S26 cell", 2, rx: 5_000_000, tx: 1_000_000), before: twoBefore, dt: 1)
check(abs(busyLine.down - 8) < 0.001 && abs(busyLine.up - 1) < 0.001,
      "same-named lines: the busy one is measured against its own counts (got \(busyLine.down) down, \(busyLine.up) up)")
check(idleLine.down == 0 && idleLine.up == 0, "same-named lines: the idle one reads 0 (got \(idleLine.down), \(idleLine.up))")
check(LineRates.key(snapLine("S26 cell", 1, rx: 0)) != LineRates.key(snapLine("S26 cell", 2, rx: 0)),
      "same-named lines get different keys, so the dashboard shows each as its own row")
// a tunnel from before handles were sent: by name, as before
let oldTunnel = LineRates.counts([snapLine("Wi-Fi", nil, rx: 1_000_000)])
check(abs(LineRates.rate(snapLine("Wi-Fi", nil, rx: 2_000_000), before: oldTunnel, dt: 2).down - 4) < 0.001,
      "a line without a handle is measured by name")
let freshLine = LineRates.rate(snapLine("S26 wifi", 3, rx: 9_000_000), before: twoBefore, dt: 1)
check(freshLine.down == 0 && freshLine.up == 0, "a line that wasn't there a second ago reads 0, not its total")
let rebuiltLine = LineRates.rate(snapLine("S26 cell", 1, rx: 10), before: twoBefore, dt: 1)
check(rebuiltLine.down == 0, "a count that went down reads 0")

// stopTunnel resumes once, whether the teardown or its deadline gets there first.
let stopOnce = OnceFlag()
check(stopOnce.take() && !stopOnce.take() && !stopOnce.take(), "the stop finishes once")

// The memory guard follows the limit iOS gives the tunnel.
check(EngineTuning.defaultMemoryGuardMB(limitMB: nil) == 44, "limit unknown: the 44 MB guard")
check(EngineTuning.defaultMemoryGuardMB(limitMB: 50.3) == 44, "50 MB limit: guard at 44")
check(EngineTuning.defaultMemoryGuardMB(limitMB: 120) == 114, "a raised limit raises the guard")
check(EngineTuning.defaultMemoryGuardMB(limitMB: 3) == 44, "a nonsense reading is ignored")

// engine-patches.sh 13: what the app says under a BBR number
do {
    var info = TunnelInfoSnapshot(assignedIp: "10.0.0.2", assignedIp6: nil, mtu: 1280, serverScheduler: nil, requestedScheduler: nil)
    check(CcStatus.line(keyID: "bbr.cwnd-gain", info: nil, askServer: true) == nil, "not connected: nothing")
    info.ccSent = "bbr.cwnd-gain=5;bbr.pacing-gain-1=1.4;bbr2.drain-gain=0.5;"
    info.ccServer = "used=2;refused=bbr2.drain-gain:impossible"
    check(CcStatus.line(keyID: "bbr.cwnd-gain", info: info, askServer: true)?.tone == .ok, "server uses it")
    check(CcStatus.line(keyID: "bbr.pacing-gains", info: info, askServer: true)?.tone == .ok, "pacing gains: by their 8 names")
    check(CcStatus.line(keyID: "bbr2.drain-gain", info: info, askServer: true)?.tone == .bad, "server refused it")
    check(CcStatus.line(keyID: "bbr.startup-gain", info: info, askServer: true) == nil, "not set: nothing")
    check(CcStatus.line(keyID: "bbr.cwnd-gain", info: info, askServer: false)?.text.contains("switch") == false, "switch off: uploads only")
    info.ccServer = nil
    check(CcStatus.line(keyID: "bbr.cwnd-gain", info: info, askServer: true)?.tone == .warn, "older server: said")
    info.ccRefusedHere = ["bbr.cwnd-gain"]
    check(CcStatus.line(keyID: "bbr.cwnd-gain", info: info, askServer: true)?.tone == .bad, "refused on this phone")
    check(CcStatus.refused("used=0;refused=all:not-allowed")["all"] == "not-allowed", "server not allowing")
}

// Home loss: the last 10 s, not the total since start (which only adds up).
do {
    var w = LossWindow()
    w.add(time: 0, sent: 0, lost: 0)
    check(w.recentPct == nil, "one reading: nothing yet")
    w.add(time: 1, sent: 0, lost: 0)
    check(w.recentPct == 0, "nothing sent: 0")
    w.add(time: 5, sent: 1000, lost: 500)          // a bad stretch
    check(w.recentPct == 50, "bad stretch shows")
    for i in 1...10 { w.add(time: 5 + Double(i) * 2, sent: 1000 + UInt64(i) * 1000, lost: 500) }
    check(w.recentPct == 0, "clean again within 10 s: \(String(describing: w.recentPct))")
    check((w.totalPct ?? 0) > 4, "the since-start total still remembers it")
    w.add(time: 40, sent: 100, lost: 0)            // a new tunnel: totals restart
    check(w.recentPct == nil && w.totalPct == 0, "new tunnel starts over")
    w.add(time: 41, sent: 200, lost: 50)
    check(w.recentPct == 50, "after restart")
}

// A line the engine gave up on is opened again (BluetoothLine). The S26's
// LineRenewalTest.kt checks the same.
do {
    var b = BluetoothLine()
    let opened = stride(from: UInt64(0), through: 90, by: 5).filter { !b.renew(now: $0 * 1000, closed: [7]).isEmpty }
    check(opened == [30, 60, 90], "a closed line: opened again every 30 s")
    var c = BluetoothLine()
    _ = c.renew(now: 0, closed: [7, 8])
    _ = c.renew(now: 20_000, closed: [8])
    check(c.renew(now: 30_000, closed: [7, 8]) == [8], "a line that is back starts over")
    check(c.renew(now: 59_999, closed: [7, 8]).isEmpty && c.renew(now: 60_000, closed: [7]) == [7], "30 s after it closed again")

    for i in ["en2", "en5", "bnep0"] { check(BluetoothLine.usable(i), "\(i) may be Bluetooth") }
    for i in ["en0", "pdp_ip0", "pdp_ip1", "utun3", "ipsec0", "lo0", "awdl0", "llw0", "bridge100", "ap1"] {
        check(!BluetoothLine.usable(i), "\(i) is not Bluetooth internet")
    }
    var bt = BondtunTunnelConfig()
    check(bt.bluetooth && BondtunTunnelConfig(providerConfiguration: [:]).bluetooth, "on by default")
    bt.bluetooth = false
    var d: [String: Any] = [:]
    bt.merged(into: &d)
    check(!BondtunTunnelConfig(providerConfiguration: d).bluetooth, "off survives the trip to the tunnel")
}

// On the S26's hotspot, the Wi-Fi line stays off while the S26's borrowed
// cellular line answers (no carrier-counted hotspot data), and comes back
// the moment it stops (the tunnel still connects on any network).
do {
    let s26 = LenderHotspot.ipv4("192.168.43.1")!
    check(s26 == 0xC0A8_2B01, "ipv4 parse")
    check(LenderHotspot.ipv4("1.2.3") == nil && LenderHotspot.ipv4("1.2.3.256") == nil, "bad ipv4")
    let cell = LenderHotspot.Borrowed(address: s26, cellular: true, ackedMs: 10_000)
    check(LenderHotspot.holdsWifi(gateway: s26, borrowed: [cell], now: 12_000),
          "S26 hotspot, its cellular line answering: no Wi-Fi line")
    check(!LenderHotspot.holdsWifi(gateway: s26, borrowed: [cell], now: 16_000),
          "borrowed line silent 6 s: Wi-Fi line back")
    check(!LenderHotspot.holdsWifi(gateway: s26, borrowed: [], now: 12_000), "no borrowed line: Wi-Fi line")
    // Bluetooth internet from a device whose cellular is borrowed already is the same SIM twice
    check(LenderHotspot.holdsBluetooth(there: ["S26 cell"], borrowed: [("S26 cell", 10_000)], now: 12_000), "borrowed and answering: no Bluetooth line")
    check(!LenderHotspot.holdsBluetooth(there: ["S26 cell"], borrowed: [("S26 cell", 10_000)], now: 16_000), "it stopped answering: the Bluetooth line is back")
    check(!LenderHotspot.holdsBluetooth(there: ["S26 cell"], borrowed: [("S26 cell", 0)], now: 1_000), "it never answered: Bluetooth line")
    check(!LenderHotspot.holdsBluetooth(there: ["S26 cell"], borrowed: [("iPad cell", 10_000)], now: 12_000), "another device's cellular: both lines")
    var never = cell; never.ackedMs = 0
    check(!LenderHotspot.holdsWifi(gateway: s26, borrowed: [never], now: 12_000), "never answered: Wi-Fi line")
    var wifiUplink = cell; wifiUplink.cellular = false
    check(!LenderHotspot.holdsWifi(gateway: s26, borrowed: [wifiUplink], now: 12_000),
          "only the lender's Wi-Fi uplink: Wi-Fi line")
    let home = LenderHotspot.ipv4("192.168.1.1")!
    let onHome = LenderHotspot.Borrowed(address: LenderHotspot.ipv4("192.168.1.50")!, cellular: true, ackedMs: 10_000)
    check(!LenderHotspot.holdsWifi(gateway: home, borrowed: [onHome], now: 12_000),
          "both phones on a home Wi-Fi: the Wi-Fi is a real line of its own")
    check(!LenderHotspot.holdsWifi(gateway: nil, borrowed: [cell], now: 12_000), "no Wi-Fi: nothing to hold")
}

// The Wi-Fi Aware test's messages and its report.
do {
    let ask = AwareAsk(action: .start)
    check(AwareAsk.decode(ask.encode()) == ask, "aware ask round trip")
    check(TestModeMessage.decode(ask.encode()) == nil, "an aware ask is no test-mode message")
    check(AwareAsk.decode(TestModeMessage().encode()) == nil, "a test-mode message is no aware ask")
    check(AwareAsk.decode(SnapshotRequest.encode(cursor: nil)) == nil, "a snapshot request is no aware ask")

    let t0 = Date(timeIntervalSince1970: 1_000)
    var p = AwarePeer(name: "iPad")
    check(p.silence(at: t0) == 0 && p.line(at: t0).contains("no answer yet"), "never answered")
    p.sent = 3
    p.heard(at: t0, rttMs: 9)
    p.heard(at: t0 + 1, rttMs: 9)
    check(p.longestSilence == 1, "one a second")
    p.heard(at: t0 + 41, rttMs: 9)
    p.heard(at: t0 + 42, rttMs: 9)
    check(p.longestSilence == 40, "a 40 s hole is remembered")
    check(p.silence(at: t0 + 142) == 100, "one still going on counts")

    var r = AwareReport(place: "Tunnel")
    for i in 0..<(AwareReport.maxEvents + 5) { r.note("event \(i)", at: t0) }
    check(r.events.count == AwareReport.maxEvents && r.events.last!.hasSuffix("event 64"), "keeps the newest events")
    check(r.events[0].hasSuffix("event 0") && r.events[AwareReport.firstEvents - 1].hasSuffix("event 19")
          && r.events[AwareReport.firstEvents].hasSuffix("event 25"), "and the first ones")
    r.peers = [p]
    check(AwareReport.decode(r.encode()) == r, "aware report round trip")
}

// When a Wi-Fi Aware link is given up and made again.
do {
    var w = AwareWatch(started: 1_000)
    check(w.ended(at: 30_999) == nil && w.ended(at: 31_000) != nil, "no answer: 30 s")
    w.trouble(at: 2_000)
    w.trouble(at: 6_000)
    check(w.ended(at: 6_999) == nil && w.ended(at: 7_000) != nil, "couldn't connect: 5 s from the first time")
    w.troubleOver()
    check(w.ended(at: 7_000) == nil, "iOS got further by itself")
    w.trouble(at: 8_000)
    w.heard(at: 9_000)
    check(w.ended(at: 23_999) == nil && w.ended(at: 24_000) != nil, "heard: up until 15 s of silence")
    var retry = AwareRetry()
    var waits: [Int] = []
    for _ in 0..<6 { waits.append(retry.waitSec); retry.failed() }
    check(waits == [3, 6, 12, 24, 48, 60], "tries get rarer while none works: \(waits)")
    retry.worked()
    check(retry.waitSec == 3, "and start over once one did")
    let ask = AwareAsk(action: .start, role: .connect, mode: .lowDelay)
    check(AwareAsk.decode(ask.encode()) == ask, "the test is told what this device does")
    check(AwarePing.decode(Data(#"{"n":3,"reply":true}"#.utf8)) == AwarePing(n: 3, reply: true), "the S26's datagram")
}

// Line sharing over one Wi-Fi Aware link: two bridges joined back to back, a
// lender that answers each borrower with what it said, two borrowers.
do {
    let borrower = AwareBridge()!, lender = AwareBridge()!
    let joined = [Task { for await f in borrower.outgoing { lender.received(f) } },
                  Task { for await f in lender.outgoing { borrower.received(f) } }]
    let (echo, echoPort) = AwareBridge.localSocket()!
    lender.setLender(port: echoPort)
    var sources = Set<UInt16>()
    /// One datagram, waited for up to 2 s.
    func read(_ fd: Int32) -> (bytes: [UInt8], from: sockaddr_in)? {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 2_000) == 1 else { return nil }
        var from = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size), buf = [UInt8](repeating: 0, count: 4096)
        let n = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &length) }
        }
        return n > 0 ? (Array(buf[0..<n]), from) : nil
    }
    func write(_ fd: Int32, _ bytes: [UInt8], _ to: sockaddr_in) {
        var to = to
        _ = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    let a = AwareBridge.localSocket()!, b = AwareBridge.localSocket()!
    let long = [UInt8](repeating: 7, count: 1402)
    for (fd, said) in [(a.fd, [UInt8(1), 2, 3]), (b.fd, long), (a.fd, [0xFF])] {
        write(fd, said, AwareBridge.local(borrower.borrowPort))
        guard let asked = read(echo) else { check(false, "reaches the lender"); break }
        check(asked.bytes == said, "arrives whole")
        sources.insert(asked.from.sin_port)
        write(echo, asked.bytes.reversed(), asked.from)
        let answer = read(fd)
        check(answer?.bytes == said.reversed() && answer?.from.sin_port == borrower.borrowPort.bigEndian,
              "the answer comes back to who asked, from where it asked")
    }
    check(sources.count == 2, "the lender tells the two borrowers apart")
    lender.setLender(port: nil)
    borrower.keepAlive()
    write(a.fd, [9], AwareBridge.local(borrower.borrowPort))
    var quiet = pollfd(fd: echo, events: Int16(POLLIN), revents: 0)
    check(poll(&quiet, 1, 300) == 0, "nothing reaches a lender that stopped")
    borrower.close()
    lender.close()
    joined.forEach { $0.cancel() }
    [echo, a.fd, b.fd].forEach { _ = close($0) }
}

// Every local link at once (LocalLinks), and which one a borrowed line uses.
do {
    check(LocalLinks.kind(of: "en0") == .wifi && LocalLinks.kind(of: "bridge100") == .hotspot
          && LocalLinks.kind(of: "en7") == .other, "links by name")
    for n in ["pdp_ip0", "lo0", "utun4", "ipsec0", "awdl0", "llw0", "ap1", "anpi0"] {
        check(LocalLinks.kind(of: n) == nil, "\(n) is no link")
    }
    let ip = { (s: String) in LenderHotspot.ipv4(s)! }
    let wifi = LocalLink(name: "en0", kind: .wifi, ip: ip("192.168.43.20"), mask: ip("255.255.255.0"), index: 1)
    let hotspot = LocalLink(name: "bridge100", kind: .hotspot, ip: ip("172.20.10.1"), mask: ip("255.255.255.240"), index: 2)
    let far = ip("10.0.0.9"), own = [wifi.ip, hotspot.ip]
    let onHotspot = LocalLinks.targets(on: hotspot, peers: [far, ip("172.20.10.3")], own: own)
    check(Set(onHotspot) == Set((2...14).map { ip("172.20.10.\($0)") }) && onHotspot.count == 13,
          "own hotspot: each joined device once, not itself nor a far one")
    let onWifi = LocalLinks.targets(on: wifi, peers: [far, hotspot.ip], own: own)
    check(onWifi.contains(far) && onWifi.count == 254, "Wi-Fi: its subnet and far peers")
    check(!onWifi.contains(hotspot.ip), "never this phone's own hotspot address")
    // Bluetooth to another iPhone while hosting: both hotspots are 172.20.10.1
    let bluetooth = LocalLink(name: "en7", kind: .other, ip: ip("172.20.10.4"), mask: ip("255.255.255.240"), index: 3)
    check(LocalLinks.targets(on: bluetooth, peers: [], own: own + [bluetooth.ip]).contains(ip("172.20.10.1")),
          "the other iPhone's 172.20.10.1 is asked on its own link")
    let large = LocalLink(name: "en0", kind: .wifi, ip: ip("10.0.5.20"), mask: ip("255.255.0.0"), index: 1)
    check(LocalLinks.targets(on: large, peers: [], own: []) == [ip("10.0.0.1")], "large network: its router only")
    let direct = LocalLink.aware("aware1", port: 50_000)
    check(LocalLinks.targets(on: direct, peers: [far], own: own + [direct.ip]) == [ip("127.0.0.1")] && direct.port == 50_000,
          "Wi-Fi Aware: only the device at the other end")
    check(wifi.port == 4600 && LinkKind.wifi.rank < LinkKind.aware.rank && LinkKind.aware.rank < LinkKind.other.rank,
          "Wi-Fi first, then Wi-Fi Aware, then Bluetooth")
    check(LocalLinks.borrowable(3, on: .hotspot) == 1 && LocalLinks.borrowable(3, on: .wifi) == 3,
          "the Wi-Fi of a device on this hotspot is this phone's own cellular")

    let good = LinkChoice.InUse(rank: 0, answeredMs: 99_000)
    let slow = LinkChoice.InUse(rank: 1, answeredMs: 99_000)
    let other = LinkChoice.Other(rank: 0, firstMs: 50_000, heardMs: 98_000)
    check(!LinkChoice.moves(from: good, to: other, now: 100_000), "as good: stays")
    check(LinkChoice.moves(from: slow, to: other, now: 100_000), "Bluetooth to Wi-Fi")
    check(!LinkChoice.moves(from: good, to: .init(rank: 1, firstMs: 0, heardMs: 99_500), now: 100_000), "never to Bluetooth while Wi-Fi answers")
    check(!LinkChoice.moves(from: slow, to: .init(rank: 0, firstMs: 95_000, heardMs: 99_500), now: 100_000), "a new link settles first")
    check(!LinkChoice.moves(from: slow, to: .init(rank: 0, firstMs: 0, heardMs: 80_000), now: 100_000), "not to one gone quiet")
    let dead = LinkChoice.InUse(rank: 0, answeredMs: 94_000)
    check(LinkChoice.moves(from: dead, to: .init(rank: 1, firstMs: 97_000, heardMs: 97_000), now: 100_000), "Wi-Fi silent: Bluetooth takes over")
    check(!LinkChoice.moves(from: dead, to: .init(rank: 1, firstMs: 0, heardMs: 93_000), now: 100_000), "both silent: stays put")

    // Both links answer questions, but no line over either gets through: ten
    // minutes of RelayManager's once-a-second look. Without a rest the line
    // moved over 180 times.
    var rest = LinkRest<Int>()
    var on = 1, since: UInt64 = 100_000, moved = 0
    for now in stride(from: UInt64(101_000), through: 700_000, by: 1000) {
        let from = LinkChoice.InUse(rank: on, answeredMs: since)
        let to = LinkChoice.Other(rank: 1 - on, firstMs: 0, heardMs: now)
        guard rest.allows(1 - on, now: now), LinkChoice.moves(from: from, to: to, now: now) else { continue }
        if LinkChoice.silent(from, now: now) { rest.rest(on, now: now) }
        on = 1 - on
        since = now
        moved += 1
    }
    check(moved > 2 && moved < 40, "a line nobody answers doesn't bounce between two links: \(moved)")
    var again = LinkRest<String>()
    again.rest("a", now: 0)
    check(!again.allows("a", now: 19_999) && again.allows("a", now: 20_000) && again.allows("b", now: 0), "rests 20 s, alone")
    again.rest("a", now: 21_000)
    check(!again.allows("a", now: 60_000) && again.allows("a", now: 61_000), "again soon: twice as long")
    again.rest("a", now: 500_000)
    check(again.allows("a", now: 520_000), "much later: 20 s again")
}

// Links switched on and off by hand.
do {
    var p = LinkPicks()
    check(p.uses("S26", .wifi) && p.uses("S26", .hotspot), "new links are used by themselves")
    check(!p.uses("S26", .other), "Bluetooth waits for its switch")
    p.set("S26", .other, true, now: 5)
    p.set("AT&T | iPhone", .wifi, false, now: 6)
    check(p.uses("S26", .other) && !p.uses("AT&T | iPhone", .wifi) && p.uses("AT&T | iPhone", .hotspot), "each link has its own switch")
    p.auto = false
    check(p.uses("S26", .other) && !p.uses("S26", .wifi), "by hand: only what was switched on")
    check(p.chosen.map { $0.device } == ["S26", "AT&T | iPhone"], "chosen links listed: \(p.chosen)")
    p.main = "wifi"
    check(LinkPicks.decodeMessage(p.encodeMessage()) == p, "the switches go to the tunnel and back")
    check(TestModeMessage.decode(p.encodeMessage()) == nil && LinkPicks.decodeMessage(peersMsg.encode()) == nil
          && LinkPicks.decodeMessage(SnapshotRequest.encode(cursor: (sinceSeq: 1, bootId: 2))) == nil, "and pass for nothing else")
}

// Who pulls from whom, and which line is filled first.
do {
    var p = LinkPicks()
    check(p.direction("S26") == .both && p.notLentTo == "" && p.uses("S26", .hotspot), "both ways until set")
    p.set("S26", .lend)
    check(!p.uses("S26", .hotspot) && p.isOn("S26", .hotspot) && p.notLentTo == "", "only lend: this device stops pulling, the link's switch stays")
    p.set("S26", .pull)
    p.set("iPad", .off)
    check(p.uses("S26", .hotspot) && !p.uses("iPad", .hotspot) && p.notLentTo == "S26\niPad", "not lent to: \(p.notLentTo)")
    p.set("iPad", .both)
    check(p.notLentTo == "S26" && p.directions.count == 1, "back to both ways leaves nothing behind")

    let s26 = LinkPicks.device("S26")
    p.set(s26, priority: -1)
    p.set("cellular", priority: 1)
    check(p.priority(s26) == -1 && p.priority("cellular") == 1 && p.priority("wifi") == 0, "priorities")
    check(LinkPicks.decodeMessage(p.encodeMessage()) == p, "direction and priority go to the tunnel and back")
    p.main = "wifi"
    check(p.priority("cellular") == 0, "with a main line there is no order")
    p.main = nil
    p.set("cellular", priority: 0)
    check(p.priorities == [s26: -1], "normal leaves nothing behind")

    let old = Data(#"{"auto":false,"choices":{"wifi|S26":true},"main":"wifi","changed":7}"#.utf8)
    let was = try? JSONDecoder().decode(LinkPicks.self, from: old)
    check(was?.auto == false && was?.main == "wifi" && was?.changed == 7 && was?.choices == ["wifi|S26": true]
          && was?.directions == [:] && was?.priorities == [:], "links kept by the version before are read")

    check(LinkPicks.wireName(" S26 ") == "S26" && LinkPicks.wireName(String(repeating: "é", count: 20)) == String(repeating: "é", count: 15),
          "a long name is cut at a whole character, 31 bytes")
    check(LinkPicks.pathLabel("Damaged iPhone") == "Damaged iP cell" && LinkPicks.pathLabel("S26", cellular: false) == "S26 wifi", "line names hold 15 bytes")
}

// A main line and a backup line picked by hand.
do {
    let s26 = LinkPicks.device("S26"), ipad = LinkPicks.device("iPad")
    var p = LinkPicks()
    var d = c.providerConfiguration(for: c.exits[0])
    p.merged(into: &d)
    check(!SplitSettings(providerConfiguration: d).usesBackupPaths && p.role("wifi") == .together, "no main line: as the profile says")
    p.main = "wifi"
    check(p.role("wifi") == .main && p.role("cellular") == .backup && p.role(s26) == .backup, "every other line stands by")
    p.merged(into: &d)
    check(SplitSettings(providerConfiguration: d).scheduler == .failover, "a main line switches over by failover")
    check(PathPolicy(providerConfiguration: d).wifi && PathPolicy(providerConfiguration: d).cellular
          && PathPolicy(providerConfiguration: d).backup == [.cellular], "cellular waits for Wi-Fi to fail")
    check(LinkPicks.atStart(d).main == "wifi", "the tunnel starts with it")
    check(LinkPicks().usesOtherLines && LinkPicks(main: "wifi").usesOtherLines
          && !LinkPicks(main: "wifi", backup: "cellular").usesOtherLines, "Bluetooth internet stays out of a picked pair")
    p.backup = s26
    check(p.role(s26) == .backup && p.role("cellular") == .off && p.role(ipad) == .off, "only the backup that was picked")
    p.main = s26
    p.backup = ipad
    check(p.role("wifi") == .backup && p.role("cellular") == .backup, "its own lines stand by behind two devices")
    p.main = "cellular"
    p.backup = "wifi"
    var off = c
    off.set(K.wifi, "off")
    var od = off.providerConfiguration(for: c.exits[0])
    p.merged(into: &od)
    check(PathPolicy(providerConfiguration: od).wifi && PathPolicy(providerConfiguration: od).backup == [.wifi], "a picked line is switched on")
}

// The backup server: picked and used by hand, by itself only with the switch
// on. The S26's tests check the same rules.
do {
    var c = AppConfig()
    c.exits = [Exit(name: "Miami", host: "203.0.113.5", key: "one", pin: "p1"),
               Exit(name: "Dallas", host: "203.0.113.9", key: "two", pin: "p2"),
               Exit(name: "Miami 2", host: "203.0.113.5", port: 444, key: "one"),
               Exit(name: "Brazil", host: "203.0.113.9", key: "two", relayed: true)]
    check(c.backupExit == nil && c.backupChoices.map(\.name) == ["Dallas"], "only another server, no countries")
    c.set(K.backupLocation, "Brazil")
    check(c.backupExit == nil, "a country is no backup")
    c.set(K.backupLocation, "Dallas")
    check(c.backupExit?.name == "Dallas", "backup picked")
    var there = c
    there.useBackup()
    check(there.currentExit?.name == "Dallas" && there.backupExit?.name == "Miami", "switched by hand, the first one is the backup")
    there.useBackup()
    check(there.currentExit?.name == "Miami" && there.backupExit?.name == "Dallas", "the same button goes back")

    check(!c.bool(K.autoSwitch), "by itself: off")
    check(BackupServerSettings(providerConfiguration: c.providerConfiguration(for: c.exits[0])) == nil, "off: the tunnel gets no backup")
    c.set(K.autoSwitch, "true")
    let d = c.providerConfiguration(for: c.exits[0])
    let b = BackupServerSettings(providerConfiguration: d)
    check(b?.name == "Dallas" && b?.server.host == "203.0.113.9" && b?.server.pin == "p2" && b?.server.serverName == "www.google.com",
          "on: the tunnel gets it")
    check(b?.server.authKey == "" && !"\(d)".contains("two"), "its key stays in the keychain")
    check(ServerSettings(providerConfiguration: d, authKey: "")?.host == "203.0.113.5", "the main server stays the main one")
    var keyed = b
    keyed?.keyRef = Data([1, 2])
    var kd = d
    keyed?.merged(into: &kd)
    check(BackupServerSettings(providerConfiguration: kd) == keyed, "its key's reference goes along")
    check(BackupServerSettings(providerConfiguration: c.providerConfiguration(for: c.exits[1])) == nil, "only for the server in use")

    let mine = "[General]\nbackup-location = Dallas\nauto-switch = true\n"
    let kept = ProfileCodec.parse(ProfileCodec.keepLocal(remote: "[General]\n", local: mine)).config
    check(kept.string(K.backupLocation) == "Dallas" && kept.bool(K.autoSwitch), "a link update keeps both")
}
do {
    var s = ServerSwitch()
    check(!s.isDue(now: 0, waiting: true, hasLine: true) && !s.isDue(now: 19_999, waiting: true, hasLine: true), "a server gets 20 s")
    check(s.isDue(now: 20_000, waiting: true, hasLine: true), "then the other one is tried")
    s.switched(now: 20_000)
    check(s.onBackup, "on the backup")
    var stays = true
    for t in stride(from: UInt64(21_000), through: 900_000, by: 1000) where s.isDue(now: t, waiting: false, hasLine: true) { stays = false }
    check(stays && s.onBackup, "and stays there while it answers")

    var both = ServerSwitch()
    var at: [UInt64] = []
    for t in stride(from: UInt64(0), through: 300_000, by: 1000) where both.isDue(now: t, waiting: true, hasLine: true) {
        both.switched(now: t)
        at.append(t)
    }
    check(at == [20_000, 60_000, 120_000, 180_000, 240_000, 300_000], "both down: they take turns, less and less often: \(at)")

    var dark = ServerSwitch()
    var early = false
    for t in stride(from: UInt64(0), through: 120_000, by: 1000) where dark.isDue(now: t, waiting: true, hasLine: false) { early = true }
    check(!early && !dark.isDue(now: 121_000, waiting: true, hasLine: true)
          && dark.isDue(now: 141_000, waiting: true, hasLine: true), "no signal isn't the server's fault")

    var no = ServerSwitch()
    _ = no.isDue(now: 0, waiting: true, hasLine: true)
    no.wasRefused()
    check(no.canSwitch, "refused by one: the other is tried")
    no.switched(now: 1000)
    check(!no.canSwitch && !no.isDue(now: 200_000, waiting: true, hasLine: true), "not back to the one that refused")
    _ = no.isDue(now: 201_000, waiting: false, hasLine: true)
    check(no.canSwitch, "until the next connection")
}

// "Go direct" rules: Apple over IPv6 too, a name for its row, and the other
// addresses of a bank's apps.
do {
    let apple = AppleRanges.completed(["17.0.0.0/8", "9.9.9.9/32"])
    check(apple.count == 2 + AppleRanges.pushV6.count && Set(apple).count == apple.count, "Apple's IPv6 push ranges join its IPv4 range")
    check(AppleRanges.completed(apple) == apple && AppleRanges.completed(["9.9.9.9/32"]) == ["9.9.9.9/32"], "once, and only with the Apple rule")
    check(AppleRanges.pushV6.allSatisfy { CIDR.normalize($0) == $0 }, "they are valid ranges")
    check(RulePresets.applePay[0].name == "Apple" && RulePresets.applePay[0].detail.contains("push"), "the Apple row has a name")
    check(RulePresets.banks[0].name == nil && RulePresets.banks[0].detail == "DOMAIN-SUFFIX", "others show their value")

    var c = AppConfig()
    c.rules = [Rule(kind: .domainSuffix, value: "chase.com", action: .direct),
               Rule(kind: .domain, value: "one.example.com", action: .direct)]
    let sent = c.providerConfiguration(for: Exit(name: "t", host: "192.0.2.1", key: "k"))
    let got = BondtunTunnelConfig(providerConfiguration: sent)
    check(got.directDomains.count == 2 && got.directSuffixes == ["chase.com"], "an exact name covers only itself")
    var older = sent
    older["bt.directSuffixes"] = nil
    check(BondtunTunnelConfig(providerConfiguration: older).directSuffixes.count == 2, "settings saved by an older app")

    // A DNS answer as the tunnel hands it over: question, a CNAME, then addresses.
    func dns(_ name: String, _ a: [[UInt8]], port: UInt8 = 53, v6: Bool = false, code: UInt8 = 0) -> Data {
        func labels(_ n: String) -> [UInt8] { n.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0] }
        var d: [UInt8] = [1, 2, 0x81, 0x80 | code, 0, 1, 0, UInt8(a.count + 1), 0, 0, 0, 0] + labels(name) + [0, 1, 0, 1]
        let alias = labels("x.cdn.example.net")
        d += [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, UInt8(alias.count)] + alias
        for x in a { d += [0xC0, 12, 0, x.count == 4 ? 1 : 28, 0, 1, 0, 0, 0, 60, 0, UInt8(x.count)] + x }
        let udp: [UInt8] = [0, port, 200, 1, 0, 0, 0, 0]
        var ip = [UInt8](repeating: 0, count: v6 ? 40 : 20)
        ip[0] = v6 ? 0x60 : 0x45
        ip[v6 ? 6 : 9] = 17
        return Data(ip + udp + d)
    }
    var stored: [DirectNames.Known] = []
    var saves = 0
    func names(_ rules: [String], _ saved: [DirectNames.Known] = [], now: Double = 1000) -> DirectNames {
        DirectNames(rules: rules, never: ["1.1.1.1"], saved: saved, now: now) { stored = $0; saves += 1 }
    }
    let n = names(["chase.com"])
    n.look(at: dns("API.mobile.chase.com", [[23, 1, 2, 3], [23, 1, 2, 4]]), now: { 1000 })
    check(n.addresses == ["23.1.2.3", "23.1.2.4"] && stored == n.known, "a bank app's own name: \(n.addresses)")
    n.look(at: dns("chase.com", [[0x26, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]], v6: true), now: { 1000 })
    check(n.addresses.last == "2620::1", "IPv6 too: \(n.addresses)")
    let had = n.known
    for other in [dns("notchase.com", [[23, 9, 9, 9]]), dns("chase.com.evil.net", [[23, 9, 9, 9]]),
                  dns("chase.com", [[23, 9, 9, 9]], port: 54), dns("chase.com", [[23, 9, 9, 9]], code: 3),
                  dns("chase.com", [[1, 1, 1, 1], [10, 0, 0, 1], [192, 168, 1, 1], [100, 64, 0, 1], [127, 0, 0, 1]]),
                  dns("chase.com", [[0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]])] {
        n.look(at: other, now: { 1000 })
    }
    check(n.known == had, "nothing else gets out of the tunnel: \(n.addresses)")
    // cut anywhere, or full of junk: never a crash
    let whole = dns("a.chase.com", [[23, 5, 5, 5]])
    for k in 0..<whole.count { n.look(at: whole.prefix(k), now: { 1000 }) }
    var seed: UInt64 = 7
    for _ in 0..<20_000 {
        var bad = whole
        for _ in 0..<4 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            bad[Int((seed >> 33) % UInt64(bad.count))] = UInt8(truncatingIfNeeded: seed >> 25)
        }
        n.look(at: bad, now: { 1000 })
    }
    check(n.known.count <= DirectNames.most, "at most \(DirectNames.most) kept")

    let day: Double = 86400
    let k = names(["chase.com"], had, now: 1000 + day)
    check(k.known == had, "kept for the next connection")
    saves = 0
    k.look(at: dns("chase.com", [[23, 1, 2, 3]]), now: { 1000 + day / 2 })
    check(saves == 0, "seen again: not saved each time")
    k.look(at: dns("chase.com", [[23, 1, 2, 3]]), now: { 1000 + day })
    check(saves == 1 && k.known[0].seen == 1000 + day, "but once a day")
    check(names(["citi.com"], had).known.isEmpty, "a removed rule takes its addresses with it")
    check(names(["chase.com"], had, now: 1000 + DirectNames.keepFor).known.isEmpty, "forgotten after two weeks")
    let full = names(["chase.com"])
    for i in 0..<200 { full.look(at: dns("chase.com", [[23, 0, 1, UInt8(i)]]), now: { 1000 + Double(i) }) }
    check(full.known.count == DirectNames.most && full.addresses.last == "23.0.1.199" && !full.addresses.contains("23.0.1.0"),
          "the oldest makes room")

    // Every packet coming down is looked at: a download's must cost next to nothing.
    var big = Data(repeating: 0, count: 1350)
    big[0] = 0x45
    var ack = Data(repeating: 0, count: 52)
    ack[0] = 0x45
    ack[9] = 6
    let start = Date()
    for _ in 0..<500_000 { full.look(at: big); full.look(at: ack) }
    let ns = Date().timeIntervalSince(start) * 1000
    print(String(format: "Go direct names: %.0f ns a packet (unoptimized build)", ns))
    check(ns < 2000, "cheap per packet: \(ns) ns")
}

print(failures == 0 ? "profile tests: all passed" : "profile tests: \(failures) failed")
exit(failures == 0 ? 0 : 1)
