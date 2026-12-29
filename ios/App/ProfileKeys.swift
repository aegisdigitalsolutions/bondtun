// Every setting a Bondtun profile can hold, in one table: where it lives, what
// it accepts, its default and a one-line note. The parser, the writer, the
// settings screens and the default profile all come from this table, so a new
// setting is one entry here plus the code that uses it.
import Foundation

struct ProfileKey: Identifiable {
    enum Kind {
        case bool
        /// A whole number. `range` (and 0 when `zero`, meaning automatic) is
        /// the usual range, shown as a hint: any number is taken.
        case int(ClosedRange<Int>, zero: Bool)
        case choice([String])
        /// Comma-separated IP addresses.
        case ips
        /// Comma-separated ports, 1-65535.
        case ports
        /// Comma-separated names (Wi-Fi network names).
        case names
        /// off, all-udp, or comma-separated ports.
        case copyPorts
        /// Any text.
        case text
        /// A website name (www.example.com), not an IP address.
        case host
        /// A number with decimals; the range is the usual one, shown as a hint.
        case decimal(ClosedRange<Double>)
        /// `count` comma-separated numbers with decimals (range: the usual one).
        case decimals(count: Int, ClosedRange<Double>)
    }

    let section: String
    let name: String
    let kind: Kind
    /// What applies when the profile leaves the key out. nil: the engine decides.
    let defaultValue: String?
    let note: String
    var advanced = false
    /// The protocol's own value, for keys with no default (BBR2 / BBR): shown, never set.
    var protocolValue: String? = nil

    var id: String { "\(section.lowercased()).\(name)" }

    /// A website name like www.google.com: labels of letters, digits and
    /// hyphens separated by dots, ending in letters (so not an IP address).
    static func isHostName(_ s: String) -> Bool {
        let labels = s.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard s.count <= 253, labels.count >= 2, let tld = labels.last,
              tld.contains(where: { $0.isLetter }) else { return false }
        return labels.allSatisfy { l in
            (1...63).contains(l.count) && l.first != "-" && l.last != "-" &&
                l.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }
    }

    /// nil when `raw` is acceptable, otherwise what is wrong.
    func problem(_ raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .bool:
            return ProfileKey.bool(v) == nil ? "\(name) takes true or false" : nil
        case .int:
            // Any whole number: the usual range is only a hint (unusual()).
            return Int(v) == nil ? "\(name) takes a whole number" : nil
        case .choice(let options):
            return options.contains(v.lowercased()) ? nil
                : "\(name) takes one of: \(options.joined(separator: ", "))"
        case .ips:
            for item in ProfileKey.split(v) where !ProfileKey.isIP(item) {
                return "\(name): \(item) is not an IP address"
            }
            return nil
        case .ports:
            for item in ProfileKey.split(v) {
                guard let p = Int(item), (1...65535).contains(p) else { return "\(name): \(item) is not a port" }
            }
            return nil
        case .copyPorts:
            let low = v.lowercased()
            if low == "off" || low == "all-udp" || low.isEmpty { return nil }
            let items = ProfileKey.split(v)
            for item in items {
                guard let p = Int(item), (1...65535).contains(p) else {
                    return "\(name) takes off, all-udp or ports (5060, 3478); \(item) is not a port"
                }
            }
            return items.count > 16 ? "\(name): at most 16 ports" : nil
        case .names, .text:
            return nil
        case .host:
            return v.isEmpty || ProfileKey.isHostName(v) ? nil : "\(name) takes a website name like www.google.com"
        case .decimal:
            guard let d = Double(v), d.isFinite else { return "\(name) takes a number" }
            return nil
        case .decimals(let count, _):
            let items = ProfileKey.split(v)
            guard items.count == count else { return "\(name) takes \(count) numbers, comma-separated" }
            for item in items {
                guard let d = Double(item), d.isFinite else { return "\(name): \(item) is not a number" }
            }
            return nil
        }
    }

    /// A heads-up when a number is outside the usual range: it is still used.
    /// nil when it's usual, or not a number (problem() covers that).
    func unusual(_ raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .int(let r, let zero):
            guard let n = Int(v), !(zero && n == 0), !r.contains(n) else { return nil }
            return "\(n) is outside the usual \(zero ? "0 or " : "")\(r.lowerBound)-\(r.upperBound). Using it anyway."
        case .decimal(let r):
            guard let d = Double(v), d.isFinite, !r.contains(d) else { return nil }
            return "\(ProfileKey.num(d)) is outside the usual \(ProfileKey.num(r.lowerBound))-\(ProfileKey.num(r.upperBound)). Using it anyway."
        case .decimals(_, let r):
            let odd = ProfileKey.split(v).compactMap(Double.init).filter { $0.isFinite && !r.contains($0) }
            guard !odd.isEmpty else { return nil }
            return "\(odd.map(ProfileKey.num).joined(separator: ", ")) outside the usual \(ProfileKey.num(r.lowerBound))-\(ProfileKey.num(r.upperBound)). Using it anyway."
        default:
            return nil
        }
    }

    static func bool(_ v: String) -> Bool? {
        switch v.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: return nil
        }
    }

    /// 10.0 as "10", 0.1 as "0.1".
    static func num(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
    }

    static func split(_ v: String) -> [String] {
        v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func isIP(_ s: String) -> Bool {
        var a4 = in_addr()
        var a6 = in6_addr()
        return inet_pton(AF_INET, s, &a4) == 1 || inet_pton(AF_INET6, s, &a6) == 1
    }
}

/// Short names for the keys the app reads.
enum K {
    static let location = "general.location"
    static let backupLocation = "general.backup-location"
    static let autoSwitch = "general.auto-switch"
    static let dnsServer = "general.dns-server"
    static let sni = "general.sni"
    static let dnsBoost = "general.dns-boost"
    static let ipv6 = "general.ipv6"
    static let killSwitch = "general.kill-switch"
    static let goDirectAfter = "general.go-direct-after"
    static let includeAllNetworks = "general.include-all-networks"
    static let excludeLocalNetworks = "general.exclude-local-networks"
    static let excludeAPNs = "general.exclude-apns"
    static let excludeCellularServices = "general.exclude-cellular-services"
    static let excludeDeviceCommunication = "general.exclude-device-communication"
    static let enforceRoutes = "general.enforce-routes"
    static let disconnectOnSleep = "general.disconnect-on-sleep"
    static let autoReconnect = "general.auto-reconnect"
    static let reconnectInterval = "general.reconnect-interval"
    static let onDemand = "general.on-demand"
    static let pauseOnWifi = "general.pause-on-wifi"
    static let pauseOnCellular = "general.pause-on-cellular"
    static let logLevel = "general.log-level"

    static let mode = "engine.mode"
    static let faxeMTU = "engine.faxe-mtu"
    static let scheduler = "engine.scheduler"
    static let serverScheduler = "engine.server-scheduler"
    static let congestion = "engine.congestion"
    static let bbr2FastConvergence = "engine.bbr2-fast-convergence"
    static let bbr2RttvarCompensation = "engine.bbr2-rttvar-compensation"
    static let copyToEveryLine = "engine.copy-to-every-line"
    static let reorder = "engine.reorder"
    static let reorderPorts = "engine.reorder-ports"
    static let reorderProfile = "engine.reorder-profile"
    static let reorderMaxWait = "engine.reorder-max-wait-ms"
    static let tcpLane = "engine.tcp-lane"
    static let tcpLaneMode = "engine.tcp-lane-mode"
    static let tcpLaneMaxFlows = "engine.tcp-lane-max-flows"
    static let tcpLaneIdle = "engine.tcp-lane-idle-timeout"
    static let reinjection = "engine.reinjection"
    static let downloadLimit = "engine.download-limit-mbps"
    static let uploadLimit = "engine.upload-limit-mbps"
    static let followPercent = "engine.follow-percent"
    static let followWindow = "engine.follow-window-ms"
    static let followStart = "engine.follow-start-mbps"
    static let uploadBurst = "engine.upload-burst-kb"
    static let multipath = "engine.multipath"
    static let pathMTU = "engine.path-mtu"
    static let pmtud = "engine.pmtud"
    static let tunMTU = "engine.tun-mtu"
    static let uploadQueue = "engine.upload-queue"
    static let fairQueueKB = "engine.upload-fair-queue-kb"
    static let holdLimit = "engine.hold-limit"
    static let deadAfter = "engine.dead-after"
    static let rescueUploads = "engine.rescue-uploads"
    static let thinConfirmations = "engine.thin-confirmations"
    static let memoryGuard = "engine.memory-guard"

    static let wifi = "lines.wifi"
    static let cellular = "lines.cellular"
    static let callLine = "lines.call-line"
    static let borrow = "lines.borrow"
    static let bluetooth = "lines.bluetooth"
    static let wifiAware = "lines.wifi-aware"
    static let awareLines = "lines.wifi-aware-lines"
    static let borrowedLines = "lines.borrowed-lines"
    static let borrowedLagLimit = "lines.borrowed-lag-limit-ms"
    static let share = "lines.share"
    static let teamKey = "lines.team-key"
    static let deviceName = "lines.device-name"
    static let peers = "lines.peers"
}

enum ProfileKeys {
    /// Sections that hold key = value settings, in the order a profile lists them.
    static let sections = ["General", "Engine", "Lines", "BBR2", "BBR"]

    static let all: [ProfileKey] = [
        // MARK: General
        ProfileKey(section: "General", name: "location", kind: .text, defaultValue: nil,
                   note: "Which [Location] to use, by its name. Empty: the first one."),
        ProfileKey(section: "General", name: "backup-location", kind: .text, defaultValue: nil,
                   note: "Your backup server: another [Location], on a different server, by its name. Use it by hand in Location, or let auto-switch go to it. Empty: none."),
        ProfileKey(section: "General", name: "auto-switch", kind: .bool, defaultValue: "false",
                   note: "When your server doesn't answer for 20 seconds, go to backup-location by itself. It stays there until you go back (Home), or until the backup stops answering too. Calls and downloads cut when it switches. Off: only you switch."),
        ProfileKey(section: "General", name: "sni", kind: .host, defaultValue: "www.google.com",
                   note: "Website name the tunnel shows in its opening handshake (SNI), so the carrier sees an ordinary visit to that site instead of a VPN, as VLESS Reality does. Your phone still checks the server by the key in its server link, so any big site works. Not used for a server link without a key. Empty: the server's address, which no website shows."),
        ProfileKey(section: "General", name: "dns-server", kind: .ips,
                   defaultValue: "1.1.1.1, 8.8.8.8, 1.0.0.1, 8.8.4.4",
                   note: "DNS servers while connected, fastest first; the rest are backups. They are reached through the tunnel."),
        ProfileKey(section: "General", name: "dns-boost", kind: .bool, defaultValue: "true",
                   note: "Send each DNS lookup on every line at once and use the first answer."),
        ProfileKey(section: "General", name: "ipv6", kind: .bool, defaultValue: "false",
                   note: "Use IPv6 inside the tunnel when your server hands it out. Off: IPv4 only; IPv6 is blocked inside the tunnel so nothing goes around it."),
        ProfileKey(section: "General", name: "kill-switch", kind: .bool, defaultValue: "false",
                   note: "Block all internet while the tunnel is reconnecting: traffic waits for the tunnel instead of going around it."),
        ProfileKey(section: "General", name: "go-direct-after", kind: .int(5...600, zero: true), defaultValue: "15",
                   note: "When your server can't be reached for this many seconds, traffic goes direct (outside the tunnel, so your carrier sees it) until the server is back, then goes back in by itself. 0: off, traffic waits for the tunnel. Never with kill-switch, nor with include-all-networks (iOS sends everything into the tunnel then)."),
        ProfileKey(section: "General", name: "include-all-networks", kind: .bool, defaultValue: "false",
                   note: "Send every app through the tunnel, even apps that try to skip VPNs. Risky on iPhone: after an app update, or if the tunnel stops badly, iOS can leave the phone with no internet at all until you restart it. Can also break AirDrop and some Apple features."),
        ProfileKey(section: "General", name: "exclude-local-networks", kind: .bool, defaultValue: "true",
                   note: "With include-all-networks: your local network (printers, the S26 hotspot, line sharing) stays outside the tunnel."),
        ProfileKey(section: "General", name: "exclude-apns", kind: .bool, defaultValue: "true",
                   note: "With include-all-networks: Apple push notifications stay outside the tunnel. iOS 16.4 and later."),
        ProfileKey(section: "General", name: "exclude-cellular-services", kind: .bool, defaultValue: "true",
                   note: "With include-all-networks: VoLTE and Wi-Fi calling stay outside the tunnel. iOS 16.4 and later."),
        ProfileKey(section: "General", name: "exclude-device-communication", kind: .bool, defaultValue: "true",
                   note: "With include-all-networks: connections to devices over USB or Wi-Fi (CarPlay, Xcode) stay outside. iOS 17.4 and later."),
        ProfileKey(section: "General", name: "enforce-routes", kind: .bool, defaultValue: "false",
                   note: "Traffic for the tunnel's addresses goes into the tunnel even when the Wi-Fi claims the same addresses."),
        ProfileKey(section: "General", name: "disconnect-on-sleep", kind: .bool, defaultValue: "false",
                   note: "Disconnect while the phone sleeps."),
        ProfileKey(section: "General", name: "auto-reconnect", kind: .bool, defaultValue: "true",
                   note: "Reconnect by itself after the tunnel drops."),
        ProfileKey(section: "General", name: "reconnect-interval", kind: .int(1...300, zero: false), defaultValue: "5",
                   note: "Seconds between reconnect attempts."),
        ProfileKey(section: "General", name: "on-demand", kind: .bool, defaultValue: "true",
                   note: "Stay connected (iOS's Connect On Demand): iOS brings Bondtun back by itself after a drop, a restart or an app update. Turning Bondtun off in the app pauses this until you connect again; turned off in iOS Settings, it comes straight back."),
        ProfileKey(section: "General", name: "pause-on-wifi", kind: .names, defaultValue: "",
                   note: "With on-demand: stay off while on these Wi-Fi networks (names, comma separated)."),
        ProfileKey(section: "General", name: "pause-on-cellular", kind: .bool, defaultValue: "false",
                   note: "With on-demand: stay off while only cellular is available."),
        ProfileKey(section: "General", name: "log-level", kind: .choice(["debug", "info", "warn", "error"]),
                   defaultValue: nil, note: "How much the engine writes to the phone's log.", advanced: true),

        // MARK: Engine
        // The limits first, in plain view: download, upload and follow-%.
        ProfileKey(section: "Engine", name: "download-limit-mbps", kind: .int(1...80000, zero: true), defaultValue: nil,
                   note: "Cap on the tunnel's download speed in Mbit/s; 0 means no cap. Unset: 1000 while the TCP lane is on."),
        ProfileKey(section: "Engine", name: "upload-limit-mbps", kind: .int(1...80000, zero: true), defaultValue: nil,
                   note: "Cap on what the tunnel sends (uploads) in Mbit/s, whatever the congestion setting. Just under your lines' real upload speed keeps them full with no queue and no loss. 0 or unset: no cap."),
        ProfileKey(section: "Engine", name: "follow-percent", kind: .int(1...1000, zero: true), defaultValue: nil,
                   note: "Uploads at this percent of what the server confirmed getting lately (the best 100 ms of follow-window-ms), whatever the congestion setting. Over 100 keeps finding more speed as the lines allow; 100 holds; under 100 slows down. With upload-limit-mbps the lower one wins. 0 or unset: off."),
        ProfileKey(section: "Engine", name: "follow-window-ms", kind: .int(100...10000, zero: false), defaultValue: "1000",
                   note: "How far back follow-percent looks for the best speed that got through, in ms. Longer keeps a good speed through short dips."),
        ProfileKey(section: "Engine", name: "follow-start-mbps", kind: .int(1...10000, zero: false), defaultValue: "10",
                   note: "Where follow-percent starts when nothing got through lately (a new connection, or after a pause), in Mbit/s."),
        ProfileKey(section: "Engine", name: "upload-burst-kb", kind: .int(2...65536, zero: false), defaultValue: "64",
                   note: "What goes out at once before upload-limit-mbps or follow-percent paces it, in KB: smaller uploads go instantly."),
        ProfileKey(section: "Engine", name: "mode", kind: .choice(["bond-tun", "faxe-tun"]), defaultValue: "bond-tun",
                   note: "bond-tun: packets inside the tunnel are as big as one packet on the lines. faxe-tun: TCP on the TCP lane moves in bigger packets inside the tunnel (faxe-mtu), so the phone handles several times fewer packets; everything else stays line-sized. faxe-tun turns the TCP lane on, and runs as bond-tun on exits through your server.",
                   advanced: true),
        ProfileKey(section: "Engine", name: "faxe-mtu", kind: .int(1280...9000, zero: false), defaultValue: "4064",
                   note: "faxe-tun's packet size inside the tunnel. The iPhone's tunnel takes at most 4064, so bigger values use 4064.",
                   advanced: true),
        ProfileKey(section: "Engine", name: "scheduler",
                   kind: .choice(["wlb-udp-pin", "wlb", "minrtt", "failover", "backup-fec"]),
                   defaultValue: "wlb-udp-pin",
                   note: "How traffic is split across lines. wlb-udp-pin: every line works, each connection and call stays on one line. wlb: same, but UDP packets are spread across lines. minrtt: the fastest line first. failover: lines set to backup wait until the others fail. backup-fec: failover plus error correction."),
        ProfileKey(section: "Engine", name: "server-scheduler", kind: .bool, defaultValue: "true",
                   note: "Ask your server to split your downloads the same way."),
        ProfileKey(section: "Engine", name: "congestion", kind: .choice(["auto", "bbr2", "bbr", "cubic", "none"]),
                   defaultValue: "auto",
                   note: "How hard each line is pushed. auto: bbr while packets are copied onto every line, otherwise bbr2. none: no limit (testing only)."),
        ProfileKey(section: "Engine", name: "bbr2-fast-convergence", kind: .bool, defaultValue: nil,
                   note: "BBRv2 reacts faster when a line's delay rises. Unset: the engine's default.", advanced: true),
        ProfileKey(section: "Engine", name: "bbr2-rttvar-compensation", kind: .bool, defaultValue: nil,
                   note: "BBRv2 leaves extra room for lines whose delay jumps around. Unset: the engine's default (on).", advanced: true),
        ProfileKey(section: "Engine", name: "copy-to-every-line", kind: .copyPorts, defaultValue: "off",
                   note: "Copy outgoing UDP packets onto every line; the first copy to arrive wins. off, all-udp, or ports (5060, 3478). BOOST rules and dns-boost add their ports. At most 16 ports in all."),
        ProfileKey(section: "Engine", name: "reorder", kind: .bool, defaultValue: "true",
                   note: "Hold packets that arrive out of order for a moment on reorder-ports, so video and web don't stutter."),
        ProfileKey(section: "Engine", name: "reorder-ports", kind: .ports, defaultValue: "443",
                   note: "UDP ports the reorder buffer watches (443 is QUIC video and web). At most 16."),
        ProfileKey(section: "Engine", name: "reorder-profile", kind: .choice(["cellular-bond", "fiber-lte"]),
                   defaultValue: "cellular-bond",
                   note: "Reorder tuning: cellular-bond for phone lines, fiber-lte for a wired line plus cellular."),
        ProfileKey(section: "Engine", name: "reorder-max-wait-ms", kind: .int(1...2000, zero: false), defaultValue: nil,
                   note: "Longest a packet is held waiting for earlier ones, in ms. Unset: the profile's own value.", advanced: true),
        ProfileKey(section: "Engine", name: "tcp-lane", kind: .bool, defaultValue: "false",
                   note: "Carry each TCP connection as its own stream across the lines. It holds uploads in a large buffer on this phone, so the delay during uploads rises."),
        ProfileKey(section: "Engine", name: "tcp-lane-mode", kind: .choice(["auto", "stream", "raw"]), defaultValue: "auto",
                   note: "auto: the TCP lane only while 2 or more lines are up.", advanced: true),
        ProfileKey(section: "Engine", name: "tcp-lane-max-flows", kind: .int(1...64, zero: false), defaultValue: "64",
                   note: "Most TCP connections the lane carries at once.", advanced: true),
        ProfileKey(section: "Engine", name: "tcp-lane-idle-timeout", kind: .int(10...3600, zero: false), defaultValue: "300",
                   note: "Seconds before an idle TCP connection in the lane is closed.", advanced: true),
        ProfileKey(section: "Engine", name: "reinjection", kind: .choice(["off", "deadline", "idle"]), defaultValue: nil,
                   note: "TCP lane only: send late data again on another line. deadline: when it runs late; idle: whenever a line is idle.",
                   advanced: true),
        ProfileKey(section: "Engine", name: "multipath", kind: .bool, defaultValue: "true",
                   note: "Use several lines at once. Off: one line at a time."),
        ProfileKey(section: "Engine", name: "path-mtu", kind: .int(1280...1500, zero: true), defaultValue: "0",
                   note: "Largest packet the lines carry. 0: the engine's default (1400). Try 1350 when a line is already inside another VPN."),
        ProfileKey(section: "Engine", name: "pmtud", kind: .bool, defaultValue: "false",
                   note: "Find the largest packet each line carries by itself (your server must allow it too)."),
        ProfileKey(section: "Engine", name: "tun-mtu", kind: .int(1280...9000, zero: true), defaultValue: nil,
                   note: "Largest packet apps may send into the tunnel. 0: automatic.", advanced: true),
        ProfileKey(section: "Engine", name: "upload-queue", kind: .int(8...1024, zero: false), defaultValue: "32",
                   note: "Packets that may wait in the one shared line before each connection takes turns. Lower: calls and games skip ahead of uploads sooner. Higher: a little more top speed on fast lines."),
        ProfileKey(section: "Engine", name: "upload-fair-queue-kb", kind: .int(16...4096, zero: false), defaultValue: "256",
                   note: "Most data (KB) waiting in the take-turns queue before the biggest sender loses packets.", advanced: true),
        ProfileKey(section: "Engine", name: "hold-limit", kind: .int(2...64, zero: false),
                   defaultValue: String(EngineTuning.iPhoneHoldLimitMB),
                   note: "Most memory (MB) for upload packets the tunnel holds: waiting, or sent and not yet confirmed. At the limit, apps wait for room instead of piling more in. The iPhone's tunnel has 50 MB in all, so keep this well under it; the engine's own limit is about 35."),
        ProfileKey(section: "Engine", name: "dead-after", kind: .int(20...120, zero: false), defaultValue: "20",
                   note: "Seconds without hearing from your server before the connection counts as dead and reconnects. Default 20, so a phone whose carrier changes its address (T-Mobile does) reconnects in seconds instead of sitting dead for 2 minutes. Lower finds a dead server or dead lines sooner; the phone then sends a tiny keepalive every 15 s so a quiet connection isn't taken for dead. 20 to 120."),
        ProfileKey(section: "Engine", name: "rescue-uploads", kind: .bool, defaultValue: "true",
                   note: "When one line can barely send, an upload stuck on it is sent again on a better line, and new uploads keep off it until it recovers. Off: uploads go as they did before this was added."),
        ProfileKey(section: "Engine", name: "thin-confirmations", kind: .bool, defaultValue: "true",
                   note: "Confirm downloads about four times a round trip instead of every second packet, so they don't fill a weak upload. Off: as it was before this was added."),
        ProfileKey(section: "Engine", name: "memory-guard", kind: .int(16...48, zero: true),
                   defaultValue: String(EngineTuning.iPhoneMemoryGuardMB),
                   note: "When the tunnel's memory reaches this (MB) and is still climbing, it stops taking new packets for a moment instead of letting iOS end it. Left out: 6 MB under the limit iOS gives the tunnel (50 MB, so 44, unless the tunnel has more). 0: off."),

        // MARK: BBR2 — how this phone sends (uploads) when congestion is bbr2.
        // No presets: a number left out keeps the protocol's own (protocolValue).
        ProfileKey(section: "BBR2", name: "startup-gain", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up: sends at its speed estimate × this, to find the line's top speed fast. Protocol: 2.885.", protocolValue: "2.885"),
        ProfileKey(section: "BBR2", name: "startup-cwnd-gain", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up: data allowed in flight, × speed × round trip. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR2", name: "startup-gain-on-loss", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up, while recovering from a loss: sends at speed × this. Protocol: 1.5.", protocolValue: "1.5"),
        ProfileKey(section: "BBR2", name: "startup-loss-events", kind: .int(0...15, zero: false), defaultValue: nil,
                   note: "Start-up ends early after this many losses in one round trip, if loss is also over loss-threshold. 0: loss never ends start-up. Protocol: 8.", protocolValue: "8"),
        ProfileKey(section: "BBR2", name: "full-growth", kind: .decimal(1.0...5.0), defaultValue: nil,
                   note: "Start-up goes on while the speed it measures grows by this factor each round trip (1.25 = 25%). Protocol: 1.25.", protocolValue: "1.25"),
        ProfileKey(section: "BBR2", name: "full-rounds", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "Start-up ends after this many round trips without that growth. Protocol: 3.", protocolValue: "3"),
        ProfileKey(section: "BBR2", name: "drain-gain", kind: .decimal(0.05...2.0), defaultValue: nil,
                   note: "Right after start-up: sends at speed × this to empty the queue start-up built. Protocol: 0.75.", protocolValue: "0.75"),
        ProfileKey(section: "BBR2", name: "cwnd-gain", kind: .decimal(0.5...20.0), defaultValue: nil,
                   note: "After start-up: data allowed in flight, × speed × round trip. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR2", name: "pacing-gains", kind: .decimals(count: 8, 0.1...5.0), defaultValue: nil,
                   note: "The 8-step cycle after start-up, speed × each step: over 1 probes for more, under 1 drains, 1 cruises. Protocol: 1.25, 0.75, 1, 1, 1.1, 1, 1, 1.", protocolValue: "1.25, 0.75, 1, 1, 1.1, 1, 1, 1"),
        ProfileKey(section: "BBR2", name: "probe-up-gain", kind: .decimal(1.0...5.0), defaultValue: nil,
                   note: "While probing for more speed: sends at speed × this. Protocol: 1.25.", protocolValue: "1.25"),
        ProfileKey(section: "BBR2", name: "probe-wait-ms", kind: .int(0...600000, zero: false), defaultValue: nil,
                   note: "Shortest wait between probes for more speed, ms. Protocol: 2000.", protocolValue: "2000"),
        ProfileKey(section: "BBR2", name: "probe-wait-random-ms", kind: .int(1...600000, zero: false), defaultValue: nil,
                   note: "Plus up to this many ms more, at random. Protocol: 1000.", protocolValue: "1000"),
        ProfileKey(section: "BBR2", name: "probe-max-rounds", kind: .int(1...10000, zero: false), defaultValue: nil,
                   note: "Probes at least every this many round trips. Protocol: 63.", protocolValue: "63"),
        ProfileKey(section: "BBR2", name: "probe-random-rounds", kind: .int(1...10000, zero: false), defaultValue: nil,
                   note: "Starts each wait a random 0 to this−1 round trips in, so probes don't line up. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR2", name: "probe-reno-gain", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Also probes as often as Reno would refill the line, × this (whole numbers). 0: off. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "loss-threshold", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Loss (%) during a probe that it treats as a full line and backs off for. Loss from radio noise above this holds it down. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR2", name: "loss-backoff", kind: .decimal(0.0...1.0), defaultValue: nil,
                   note: "On loss, cuts its speed and in-flight limits by this share (0.3 = 30%). Protocol: 0.3.", protocolValue: "0.3"),
        ProfileKey(section: "BBR2", name: "headroom", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Stays this % under the in-flight level where loss began, leaving room for other traffic. Protocol: 15.", protocolValue: "15"),
        ProfileKey(section: "BBR2", name: "refill-and-increase", kind: .int(0...100000000, zero: false), defaultValue: nil,
                   note: "Bytes added to its in-flight ceiling each time it refills before probing. Protocol: 0.", protocolValue: "0"),
        ProfileKey(section: "BBR2", name: "min-rtt-window-ms", kind: .int(1...600000, zero: false), defaultValue: nil,
                   note: "How long the lowest delay it saw stays its baseline, ms. Protocol: 2500.", protocolValue: "2500"),
        ProfileKey(section: "BBR2", name: "probe-rtt-every-ms", kind: .int(1...600000, zero: false), defaultValue: nil,
                   note: "How often it slows down to measure the lowest delay again, ms. Protocol: 2500.", protocolValue: "2500"),
        ProfileKey(section: "BBR2", name: "probe-rtt-ms", kind: .int(0...60000, zero: false), defaultValue: nil,
                   note: "How long each of those slow-downs lasts, ms. Protocol: 200.", protocolValue: "200"),
        ProfileKey(section: "BBR2", name: "probe-rtt-gain", kind: .decimal(0.05...1.0), defaultValue: nil,
                   note: "Data in flight during that slow-down, × the usual amount. Protocol: 0.75.", protocolValue: "0.75"),
        ProfileKey(section: "BBR2", name: "initial-cwnd", kind: .int(2...100000, zero: false), defaultValue: nil,
                   note: "Packets it sends before the first answer comes back. Protocol: 32.", protocolValue: "32"),
        ProfileKey(section: "BBR2", name: "min-cwnd", kind: .int(1...100000, zero: false), defaultValue: nil,
                   note: "Fewest packets it ever keeps in flight. Protocol: 4.", protocolValue: "4"),
        ProfileKey(section: "BBR2", name: "extra-ack-gain", kind: .int(0...100, zero: false), defaultValue: nil,
                   note: "Extra in-flight room for answers that arrive in bursts (common on Wi-Fi and cellular), × the burst it measures. 0: none. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "extra-ack-max-ms", kind: .decimal(0.0...10000.0), defaultValue: nil,
                   note: "Most extra room for bursty answers, in ms of sending. Protocol: 100.", protocolValue: "100"),
        ProfileKey(section: "BBR2", name: "extra-ack-rounds", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "Round trips that burst measurement covers. Protocol: 5.", protocolValue: "5"),
        ProfileKey(section: "BBR2", name: "extra-ack-rounds-startup", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "The same, while starting up. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "extra-ack-in-startup", kind: .bool, defaultValue: nil,
                   note: "Allows that extra room while starting up. Protocol: true.", protocolValue: "true"),
        ProfileKey(section: "BBR2", name: "ack-epoch-reset", kind: .int(1...2000000000, zero: false), defaultValue: nil,
                   note: "Bytes after which the burst measurement starts over. Protocol: 1048580.", protocolValue: "1048580"),
        ProfileKey(section: "BBR2", name: "pacing-margin", kind: .decimal(0.0...50.0), defaultValue: nil,
                   note: "Sends this % under its speed estimate. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "max-rtt-rounds", kind: .int(1...1000, zero: false), defaultValue: nil,
                   note: "Round trips its highest-delay measurement covers (for delay compensation). Protocol: 5.", protocolValue: "5"),
        ProfileKey(section: "BBR2", name: "rtt-comp-startup", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Delay compensation, start-up: adds in-flight room once delay passes the lowest delay × (1 + this). Needs bbr2-rttvar-compensation on. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR2", name: "rtt-comp", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Delay compensation after start-up: the same, × (1 + this). Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "rtt-comp-cwnd", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "How much room delay compensation adds, × the delay swing. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR2", name: "fast-conv-rounds", kind: .int(0...1000, zero: false), defaultValue: nil,
                   note: "Fast convergence: waits this many round trips plus 1 between probes. Needs bbr2-fast-convergence on. Protocol: 4.", protocolValue: "4"),
        ProfileKey(section: "BBR2", name: "fast-conv-random-rounds", kind: .int(1...1000, zero: false), defaultValue: nil,
                   note: "Fast convergence: plus up to this many more at random. Protocol: 4.", protocolValue: "4"),
        ProfileKey(section: "BBR2", name: "fast-conv-rtt", kind: .decimal(1.0...100.0), defaultValue: nil,
                   note: "Fast convergence: a delay this × the lowest delay counts as a queue forming. Protocol: 1.25.", protocolValue: "1.25"),
        ProfileKey(section: "BBR2", name: "fast-conv-jitter-us", kind: .decimal(0.0...1000000.0), defaultValue: nil,
                   note: "Fast convergence: delay jitter it ignores, µs. Protocol: 2000.", protocolValue: "2000"),
        ProfileKey(section: "BBR2", name: "fast-conv-again", kind: .decimal(1.0...100.0), defaultValue: nil,
                   note: "Fast convergence: a speed rise of this × the last one starts a new probe right away. Protocol: 1.2.", protocolValue: "1.2"),
        ProfileKey(section: "BBR2", name: "max-queue-ms", kind: .int(0...10000, zero: false), defaultValue: nil,
                   note: "How long data may wait on one line, ms, so a full line doesn't slow the rest. Uploads only. 0: no limit, as the protocol. Bondtun: 100.", protocolValue: "100"),

        // MARK: BBR — the same for congestion bbr.
        ProfileKey(section: "BBR", name: "startup-gain", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up: sends at its speed estimate × this, to find the line's top speed fast. Protocol: 2.885.", protocolValue: "2.885"),
        ProfileKey(section: "BBR", name: "startup-cwnd-gain", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up: data allowed in flight, × speed × round trip. Protocol: 2.885.", protocolValue: "2.885"),
        ProfileKey(section: "BBR", name: "slow-startup-on-loss", kind: .bool, defaultValue: nil,
                   note: "Start-up slows to startup-gain-on-loss while it recovers from a loss. Protocol: false.", protocolValue: "false"),
        ProfileKey(section: "BBR", name: "startup-gain-on-loss", kind: .decimal(0.1...10.0), defaultValue: nil,
                   note: "Start-up while recovering from a loss, with slow-startup-on-loss on: sends at speed × this. Protocol: 1.5.", protocolValue: "1.5"),
        ProfileKey(section: "BBR", name: "full-growth", kind: .decimal(1.0...5.0), defaultValue: nil,
                   note: "Start-up goes on while the speed it measures grows by this factor each round trip (1.1 = 10%). Protocol: 1.1.", protocolValue: "1.1"),
        ProfileKey(section: "BBR", name: "full-rounds", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "Start-up ends after this many round trips without that growth. Protocol: 3.", protocolValue: "3"),
        ProfileKey(section: "BBR", name: "drain-gain", kind: .decimal(0.05...2.0), defaultValue: nil,
                   note: "Right after start-up: sends at speed × this to empty the queue start-up built. Protocol: 0.3466.", protocolValue: "0.3466"),
        ProfileKey(section: "BBR", name: "cwnd-gain", kind: .decimal(0.5...20.0), defaultValue: nil,
                   note: "After start-up: data allowed in flight, × speed × round trip. Protocol: 2.5.", protocolValue: "2.5"),
        ProfileKey(section: "BBR", name: "pacing-gains", kind: .decimals(count: 8, 0.1...5.0), defaultValue: nil,
                   note: "The 8-step cycle after start-up, speed × each step: over 1 probes for more, under 1 drains, 1 cruises. Protocol: 1.25, 0.75, 1, 1, 1, 1, 1, 1.", protocolValue: "1.25, 0.75, 1, 1, 1, 1, 1, 1"),
        ProfileKey(section: "BBR", name: "bw-window-rounds", kind: .int(1...1000, zero: false), defaultValue: nil,
                   note: "Round trips its top-speed measurement covers. Protocol: 10.", protocolValue: "10"),
        ProfileKey(section: "BBR", name: "min-rtt-window-ms", kind: .int(1...600000, zero: false), defaultValue: nil,
                   note: "How long the lowest delay it saw stays its baseline, ms. Protocol: 10000.", protocolValue: "10000"),
        ProfileKey(section: "BBR", name: "probe-rtt-every-ms", kind: .int(1...600000, zero: false), defaultValue: nil,
                   note: "How often it slows down to measure the lowest delay again, ms. Protocol: 10000.", protocolValue: "10000"),
        ProfileKey(section: "BBR", name: "probe-rtt-ms", kind: .int(0...60000, zero: false), defaultValue: nil,
                   note: "How long each of those slow-downs lasts, ms. Protocol: 100.", protocolValue: "100"),
        ProfileKey(section: "BBR", name: "probe-rtt-gain", kind: .decimal(0.05...1.0), defaultValue: nil,
                   note: "Data in flight during that slow-down, × the usual amount. Protocol: 0.75.", protocolValue: "0.75"),
        ProfileKey(section: "BBR", name: "initial-rtt-ms", kind: .int(1...10000, zero: false), defaultValue: nil,
                   note: "Delay it assumes before the first measurement, ms. Protocol: 100.", protocolValue: "100"),
        ProfileKey(section: "BBR", name: "initial-cwnd", kind: .int(2...100000, zero: false), defaultValue: nil,
                   note: "Packets it sends before the first answer comes back. Protocol: 10.", protocolValue: "10"),
        ProfileKey(section: "BBR", name: "min-cwnd", kind: .int(1...100000, zero: false), defaultValue: nil,
                   note: "Fewest packets it ever keeps in flight. Protocol: 4.", protocolValue: "4"),
        ProfileKey(section: "BBR", name: "extra-ack-gain", kind: .int(0...100, zero: false), defaultValue: nil,
                   note: "Extra in-flight room for answers that arrive in bursts (common on Wi-Fi and cellular), × the burst it measures. 0: none. Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR", name: "extra-ack-max-ms", kind: .decimal(0.0...10000.0), defaultValue: nil,
                   note: "Most extra room for bursty answers, in ms of sending. Protocol: 200.", protocolValue: "200"),
        ProfileKey(section: "BBR", name: "extra-ack-rounds", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "Round trips that burst measurement covers. Protocol: 5.", protocolValue: "5"),
        ProfileKey(section: "BBR", name: "extra-ack-rounds-startup", kind: .int(1...100, zero: false), defaultValue: nil,
                   note: "The same, while starting up. Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR", name: "extra-ack-in-startup", kind: .bool, defaultValue: nil,
                   note: "Allows that extra room while starting up. Protocol: true.", protocolValue: "true"),
        ProfileKey(section: "BBR", name: "ack-epoch-reset", kind: .int(1...2000000000, zero: false), defaultValue: nil,
                   note: "Bytes after which the burst measurement starts over. Protocol: 1505760000.", protocolValue: "1505760000"),
        ProfileKey(section: "BBR", name: "pacing-margin", kind: .decimal(0.0...50.0), defaultValue: nil,
                   note: "Sends this % under its speed estimate. Protocol: 0.", protocolValue: "0"),
        ProfileKey(section: "BBR", name: "max-rtt-rounds", kind: .decimal(1.0...1000.0), defaultValue: nil,
                   note: "Round trips its highest-delay measurement covers (for delay compensation). Protocol: 5.", protocolValue: "5"),
        ProfileKey(section: "BBR", name: "rtt-comp-startup", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Delay compensation, start-up: adds in-flight room once delay passes the lowest delay × (1 + this). Protocol: 2.", protocolValue: "2"),
        ProfileKey(section: "BBR", name: "rtt-comp", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "Delay compensation after start-up: the same, × (1 + this). Protocol: 1.", protocolValue: "1"),
        ProfileKey(section: "BBR", name: "rtt-comp-cwnd", kind: .decimal(0.0...100.0), defaultValue: nil,
                   note: "How much room delay compensation adds, × the delay swing. Protocol: 1.", protocolValue: "1"),

        // MARK: Lines
        ProfileKey(section: "Lines", name: "wifi", kind: .choice(["on", "off", "backup"]), defaultValue: "on",
                   note: "Use this phone's Wi-Fi as a line. backup: with scheduler failover or backup-fec, it waits until the others fail."),
        ProfileKey(section: "Lines", name: "cellular", kind: .choice(["on", "off", "backup"]), defaultValue: "on",
                   note: "Use this phone's cellular as a line. backup: as for wifi."),
        ProfileKey(section: "Lines", name: "bluetooth", kind: .choice(["on", "off"]), defaultValue: "on",
                   note: "Internet over Bluetooth as an extra line, whenever it is connected. It adds to uploads; downloads and calls stay on the faster lines, unless none of them works."),
        ProfileKey(section: "Lines", name: "wifi-aware", kind: .bool, defaultValue: "false",
                   note: "The Wi-Fi Aware test: can your devices link to each other with no hotspot? On: More → Switches shows the test, which runs only when you start it. The lines have their own setting, wifi-aware-lines."),
        ProfileKey(section: "Lines", name: "wifi-aware-lines", kind: .choice(["off", "answer", "connect"]), defaultValue: "off",
                   note: "Share lines straight between iPhones and iPads over Wi-Fi Aware, with no hotspot. Pair them first in the Wi-Fi Aware test. answer on one device, connect on the others: two that do the same don't link. New, and not proven with the phone locked. Uses more battery. The S26 doesn't have it."),
        ProfileKey(section: "Lines", name: "call-line", kind: .choice(["cellular", "wifi", "borrowed", "auto", "off"]), defaultValue: "cellular",
                   note: "The line a SIP call runs on, sound and signalling: cellular (this phone's own), wifi, borrowed, or auto (the least delay). The call stays there and moves only if that line dies; while you talk, everything else uses your other lines, if they can carry it. If the line you pick isn't there, it's the one with the least delay. off: a call is placed like any other traffic. Covers calls through the tunnel (SIP apps on UDP), not the phone's regular calls."),
        ProfileKey(section: "Lines", name: "borrow", kind: .bool, defaultValue: "true",
                   note: "Use lines your other devices share (same team key, same Wi-Fi)."),
        ProfileKey(section: "Lines", name: "borrowed-lines", kind: .choice(["on", "backup"]), defaultValue: "on",
                   note: "backup: borrowed lines only carry traffic when this phone's own lines fail."),
        ProfileKey(section: "Lines", name: "borrowed-lag-limit-ms", kind: .int(200...10000, zero: true), defaultValue: "1000",
                   note: "A borrowed line whose delay stays at least this many ms, and 3× your best other line, for 5 seconds is benched: 30 s the first time, longer if it keeps going bad (up to 5 min). Never while it's your only good line. 0: never bench."),
        ProfileKey(section: "Lines", name: "share", kind: .bool, defaultValue: "false",
                   note: "Lend this phone's cellular to your other devices on the same Wi-Fi."),
        ProfileKey(section: "Lines", name: "team-key", kind: .text, defaultValue: "",
                   note: "The same key on every device and in Bondtun on the S26; it keeps strangers off your lines."),
        ProfileKey(section: "Lines", name: "device-name", kind: .text, defaultValue: "iPhone",
                   note: "The name your other devices see for this one."),
        ProfileKey(section: "Lines", name: "peers", kind: .ips, defaultValue: "",
                   note: "Extra addresses to look for sharing devices at, besides the Wi-Fi scan."),
    ]

    static let byID: [String: ProfileKey] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func keys(in section: String) -> [ProfileKey] {
        all.filter { $0.section == section }
    }
}
