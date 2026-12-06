// Every setting a Bondtun profile can hold, in one table: where it lives, what
// it accepts, its default and a one-line note. The parser, the writer, the
// settings screens and the default profile all come from this table, so a new
// setting is one entry here plus the code that uses it.
import Foundation

struct ProfileKey: Identifiable {
    enum Kind {
        case bool
        /// A whole number in `range`; `zero` also allows 0 (meaning automatic).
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
        /// A number with decimals in the range.
        case decimal(ClosedRange<Double>)
        /// `count` comma-separated numbers with decimals, each in the range.
        case decimals(count: Int, ClosedRange<Double>)
    }

    let section: String
    let name: String
    let kind: Kind
    /// What applies when the profile leaves the key out. nil: the engine decides.
    let defaultValue: String?
    let note: String
    var advanced = false

    var id: String { "\(section.lowercased()).\(name)" }

    /// nil when `raw` is acceptable, otherwise what is wrong.
    func problem(_ raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .bool:
            return ProfileKey.bool(v) == nil ? "\(name) takes true or false" : nil
        case .int(let range, let zero):
            guard let n = Int(v) else { return "\(name) takes a whole number" }
            if zero && n == 0 { return nil }
            return range.contains(n) ? nil
                : "\(name) must be \(zero ? "0 or " : "")\(range.lowerBound)-\(range.upperBound)"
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
        case .decimal, .decimals:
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
    static let dnsServer = "general.dns-server"
    static let dnsBoost = "general.dns-boost"
    static let ipv6 = "general.ipv6"
    static let killSwitch = "general.kill-switch"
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
    static let multipath = "engine.multipath"
    static let pathMTU = "engine.path-mtu"
    static let pmtud = "engine.pmtud"
    static let tunMTU = "engine.tun-mtu"
    static let uploadQueue = "engine.upload-queue"
    static let fairQueueKB = "engine.upload-fair-queue-kb"
    static let holdLimit = "engine.hold-limit"
    static let memoryGuard = "engine.memory-guard"

    static let wifi = "lines.wifi"
    static let cellular = "lines.cellular"
    static let borrow = "lines.borrow"
    static let borrowedLines = "lines.borrowed-lines"
    static let share = "lines.share"
    static let teamKey = "lines.team-key"
    static let deviceName = "lines.device-name"
    static let peers = "lines.peers"
}

enum ProfileKeys {
    /// Sections that hold key = value settings, in the order a profile lists them.
    static let sections = ["General", "Engine", "Lines"]

    static let all: [ProfileKey] = [
        // MARK: General
        ProfileKey(section: "General", name: "location", kind: .text, defaultValue: nil,
                   note: "Which [Location] to use, by its name. Empty: the first one."),
        ProfileKey(section: "General", name: "dns-server", kind: .ips,
                   defaultValue: "1.1.1.1, 8.8.8.8, 1.0.0.1, 8.8.4.4",
                   note: "DNS servers while connected, fastest first; the rest are backups. They are reached through the tunnel."),
        ProfileKey(section: "General", name: "dns-boost", kind: .bool, defaultValue: "true",
                   note: "Send each DNS lookup on every line at once and use the first answer."),
        ProfileKey(section: "General", name: "ipv6", kind: .bool, defaultValue: "false",
                   note: "Use IPv6 inside the tunnel when your server hands it out. Off: IPv4 only; IPv6 is blocked inside the tunnel so nothing goes around it."),
        ProfileKey(section: "General", name: "kill-switch", kind: .bool, defaultValue: "false",
                   note: "Block all internet while the tunnel is down or reconnecting (turns on include-all-networks)."),
        ProfileKey(section: "General", name: "include-all-networks", kind: .bool, defaultValue: "false",
                   note: "Send every app through the tunnel, even apps that try to skip VPNs. Can break AirDrop and some Apple features."),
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
        ProfileKey(section: "General", name: "on-demand", kind: .bool, defaultValue: "false",
                   note: "Always on: iOS connects Bondtun by itself whenever there is internet. Turning Bondtun off in the app pauses this until you connect again."),
        ProfileKey(section: "General", name: "pause-on-wifi", kind: .names, defaultValue: "",
                   note: "With on-demand: stay off while on these Wi-Fi networks (names, comma separated)."),
        ProfileKey(section: "General", name: "pause-on-cellular", kind: .bool, defaultValue: "false",
                   note: "With on-demand: stay off while only cellular is available."),
        ProfileKey(section: "General", name: "log-level", kind: .choice(["debug", "info", "warn", "error"]),
                   defaultValue: nil, note: "How much the engine writes to the phone's log.", advanced: true),

        // MARK: Engine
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
        ProfileKey(section: "Engine", name: "download-limit-mbps", kind: .int(1...80000, zero: true), defaultValue: nil,
                   note: "Cap on the tunnel's download speed in Mbit/s; 0 means no cap. Unset: 1000 while the TCP lane is on.", advanced: true),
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
        ProfileKey(section: "Engine", name: "memory-guard", kind: .int(16...48, zero: true),
                   defaultValue: String(EngineTuning.iPhoneMemoryGuardMB),
                   note: "When the tunnel's memory reaches this (MB) and is still climbing, it stops taking new packets for a moment instead of letting iOS end it at 50. 0: off."),

        // MARK: Lines
        ProfileKey(section: "Lines", name: "wifi", kind: .choice(["on", "off", "backup"]), defaultValue: "on",
                   note: "Use this phone's Wi-Fi as a line. backup: with scheduler failover or backup-fec, it waits until the others fail."),
        ProfileKey(section: "Lines", name: "cellular", kind: .choice(["on", "off", "backup"]), defaultValue: "on",
                   note: "Use this phone's cellular as a line. backup: as for wifi."),
        ProfileKey(section: "Lines", name: "borrow", kind: .bool, defaultValue: "true",
                   note: "Use lines your other devices share (same team key, same Wi-Fi)."),
        ProfileKey(section: "Lines", name: "borrowed-lines", kind: .choice(["on", "backup"]), defaultValue: "on",
                   note: "backup: borrowed lines only carry traffic when this phone's own lines fail."),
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
