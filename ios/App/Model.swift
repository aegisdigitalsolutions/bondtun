// Bondtun app settings: everything the screens edit, saved on the device, and
// turned into the tunnel's configuration when connecting.
import Foundation

// MARK: - Modes

enum Mode: String, Codable, CaseIterable, Identifiable {
    case speed, calls, money, security
    var id: String { rawValue }

    var title: String {
        switch self {
        case .speed: return "Speed"
        case .calls: return "Calls"
        case .money: return "Money"
        case .security: return "Security"
        }
    }

    var symbol: String {
        switch self {
        case .speed: return "bolt.fill"
        case .calls: return "phone.fill"
        case .money: return "creditcard.fill"
        case .security: return "lock.shield.fill"
        }
    }

    var summary: String {
        switch self {
        case .speed:
            return "Every line works at once. Each connection and each call stays in its own lane, and many connections spread across all of them."
        case .calls:
            return "Lowest delay. Everything your calls send (SIP, WhatsApp, FaceTime, Wi-Fi calling apps) is copied onto every line, so a line dropping out never drops the call."
        case .money:
            return "One steady line at a time, the others wait as backup, so banks and payment apps see a stable connection. Apple Pay, Wallet and your Go direct rules skip the exit server."
        case .security:
            return "Everything goes through the exit server, nothing skips it, and a kill switch blocks all traffic if the tunnel drops. Go direct rules are ignored."
        }
    }
}

// MARK: - Locations (exit servers)

struct Exit: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var flag: String = "🌐"
    var host: String
    var port: Int = 10020
    var key: String
    var pin: String = ""
    var insecure: Bool = false
    /// A location your server reaches through another VPN (link has relay=1).
    /// Optional so configs saved before it existed still load.
    var relayed: Bool? = nil

    var address: String { "\(host):\(port)" }
}

// MARK: - Rules

enum RuleKind: String, Codable, CaseIterable, Identifiable {
    case domainSuffix, domain, ipRange, port
    var id: String { rawValue }

    var title: String {
        switch self {
        case .domainSuffix: return "Website + subdomains"
        case .domain: return "Exact website"
        case .ipRange: return "IP address or range"
        case .port: return "Port (calls)"
        }
    }

    var tag: String {
        switch self {
        case .domainSuffix: return "DOMAIN-SUFFIX"
        case .domain: return "DOMAIN"
        case .ipRange: return "IP-CIDR"
        case .port: return "DST-PORT"
        }
    }

    var placeholder: String {
        switch self {
        case .domainSuffix: return "chase.com"
        case .domain: return "secure.chase.com"
        case .ipRange: return "17.0.0.0/8 or 1.2.3.4"
        case .port: return "5060"
        }
    }

    var help: String {
        switch self {
        case .domainSuffix:
            return "Matches the site and its www. address. Looked up when you connect, so a site that moves to new addresses needs a reconnect."
        case .domain:
            return "Matches exactly this name. Looked up when you connect."
        case .ipRange:
            return "One address (1.2.3.4) or a whole range in CIDR form (17.0.0.0/8). Works for IPv4 and IPv6."
        case .port:
            return "A UDP port your calling app uses (SIP is usually 5060). Packets to it are copied onto every line so calls survive a line dropping. Up to 16 ports."
        }
    }

    var actions: [RuleAction] {
        self == .port ? [.callBoost] : [.direct, .block]
    }
}

enum RuleAction: String, Codable, CaseIterable, Identifiable {
    case direct, block, callBoost
    var id: String { rawValue }

    var title: String {
        switch self {
        case .direct: return "Go direct"
        case .block: return "Block"
        case .callBoost: return "Call boost"
        }
    }

    var help: String {
        switch self {
        case .direct: return "Skips the exit server and uses this device's normal internet connection. For banks and payment apps that refuse server addresses."
        case .block: return "Drops the traffic. For ads and trackers."
        case .callBoost: return "Copies the packets onto every line."
        }
    }

    var symbol: String {
        switch self {
        case .direct: return "arrow.uturn.right.circle.fill"
        case .block: return "nosign"
        case .callBoost: return "waveform.circle.fill"
        }
    }
}

struct Rule: Codable, Identifiable, Hashable {
    var id = UUID()
    var kind: RuleKind
    var value: String
    var action: RuleAction
    var enabled = true

    /// nil = valid; otherwise what is wrong, in plain words.
    static func problem(kind: RuleKind, value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return "Enter a value." }
        switch kind {
        case .domain, .domainSuffix:
            let ok = v.contains(".") && !v.contains(" ") && !v.contains("/") && !v.contains(":")
            return ok ? nil : "Enter a website name like chase.com (no https://)."
        case .ipRange:
            return CIDR.normalize(v) == nil ? "Enter an address like 1.2.3.4 or a range like 17.0.0.0/8." : nil
        case .port:
            guard let p = Int(v), (1...65535).contains(p) else { return "Enter a port number from 1 to 65535." }
            return nil
        }
    }
}

enum CIDR {
    /// "1.2.3.4" -> "1.2.3.4/32"; validates IPv4 and IPv6 forms.
    static func normalize(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: "/", maxSplits: 1).map(String.init)
        guard let host = parts.first else { return nil }
        let v6 = host.contains(":")
        if v6 {
            var a = in6_addr()
            guard inet_pton(AF_INET6, host, &a) == 1 else { return nil }
        } else {
            var a = in_addr()
            guard inet_pton(AF_INET, host, &a) == 1 else { return nil }
        }
        let maxP = v6 ? 128 : 32
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...maxP).contains(p) else { return nil }
            return "\(host)/\(p)"
        }
        return "\(host)/\(maxP)"
    }
}

/// Ready-made rule sets offered in the Rules screen.
enum RulePresets {
    static let banks: [Rule] = [
        "chase.com", "bankofamerica.com", "wellsfargo.com", "capitalone.com", "citi.com",
        "usbank.com", "navyfederal.org", "americanexpress.com", "discover.com", "paypal.com",
        "venmo.com", "cash.app", "squareup.com", "zellepay.com", "plaid.com",
    ].map { Rule(kind: .domainSuffix, value: $0, action: .direct) }

    static let applePay: [Rule] = [Rule(kind: .ipRange, value: "17.0.0.0/8", action: .direct)]

    static let calls: [Rule] = ["5060", "5061", "3478", "4500"].map {
        Rule(kind: .port, value: $0, action: .callBoost)
    }

    static let ads: [Rule] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
        "app-measurement.com", "ads.yahoo.com",
    ].map { Rule(kind: .domainSuffix, value: $0, action: .block) }
}

// MARK: - Lines and engine options

struct LinesConfig: Codable, Equatable {
    var wifi = true
    var cellular = true
    var borrow = true
    var share = false
    var teamKey = ""
    var deviceName = "iPhone"
    var peers: [String] = []
}

enum PacketSize: String, Codable, CaseIterable, Identifiable {
    case standard, safe, small
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "Standard"
        case .safe: return "Safe for double tunnels"
        case .small: return "Small"
        }
    }
    var pathMTU: Int {
        switch self {
        case .standard: return 0
        case .safe: return 1350
        case .small: return 1300
        }
    }
}

struct EngineConfig: Codable, Equatable {
    /// The TCP lane: stored under a new name so it starts off for everyone,
    /// including phones that saved it on. It parks each upload in a large
    /// buffer on the phone (upload ping climbed to seconds), and side-by-side
    /// tests showed no gain.
    var tcpLaneSetting: Bool?
    var hybridTCP: Bool {
        get { tcpLaneSetting ?? false }
        set { tcpLaneSetting = newValue }
    }
    var reorderQUIC = true
    var packetSize: PacketSize = .standard
    var autoReconnect = true
    var dns: [String] = DNSPreset.fastest.servers
    // New settings are optional in storage so older saved settings still load.
    var dnsBoostSetting: Bool?

    /// Every DNS lookup goes out on every line at once; the fastest answer wins.
    var dnsBoost: Bool {
        get { dnsBoostSetting ?? true }
        set { dnsBoostSetting = newValue }
    }
}

/// DNS server sets offered in More → DNS.
enum DNSPreset: String, CaseIterable, Identifiable {
    case fastest, fastestBackups, blockAds, blockMalware, controlD
    var id: String { rawValue }

    var title: String {
        switch self {
        case .fastest: return "Fastest: Cloudflare + Google"
        case .fastestBackups: return "Fastest, with extra backups (+ Quad9)"
        case .blockAds: return "Block ads and trackers: AdGuard"
        case .blockMalware: return "Block malware: Cloudflare + Quad9"
        case .controlD: return "Control D (no filtering)"
        }
    }

    var servers: [String] {
        switch self {
        case .fastest: return ["1.1.1.1", "8.8.8.8", "1.0.0.1", "8.8.4.4"]
        case .fastestBackups: return ["1.1.1.1", "8.8.8.8", "9.9.9.9", "1.0.0.1", "8.8.4.4", "149.112.112.112"]
        case .blockAds: return ["94.140.14.14", "94.140.15.15"]
        case .blockMalware: return ["1.1.1.2", "9.9.9.9", "1.0.0.2", "149.112.112.112"]
        case .controlD: return ["76.76.2.0", "76.76.10.0"]
        }
    }
}

// MARK: - Everything together

struct AppConfig: Codable, Equatable {
    var mode: Mode = .speed
    var exits: [Exit] = []
    var activeExit: UUID?
    var rules: [Rule] = RulePresets.calls
    var lines = LinesConfig()
    var engine = EngineConfig()

    var currentExit: Exit? {
        exits.first { $0.id == activeExit } ?? exits.first
    }

    var callPorts: [UInt16] {
        var out: [UInt16] = []
        for r in rules where r.enabled && r.kind == .port && r.action == .callBoost {
            if let p = UInt16(r.value.trimmingCharacters(in: .whitespaces)), !out.contains(p) { out.append(p) }
        }
        return Array(out.prefix(16))
    }

    /// The tunnel's configuration for the current mode, location and rules.
    func providerConfiguration(for exit: Exit) -> [String: Any] {
        var d: [String: Any] = [:]
        ServerSettings(host: exit.host, port: exit.port, serverName: "", authKey: exit.key,
                       insecure: exit.insecure, pin: exit.pin).merged(into: &d)

        // Copied onto every line: call ports, plus DNS (port 53) with DNS boost on.
        let ports = Array(callPorts.prefix(15))
        var copied = ports
        if engine.dnsBoost && !copied.contains(53) { copied.append(53) }
        var scheduler: Scheduler = .wlbUdpPin
        var redundant = !copied.isEmpty
        var redundantPorts = copied
        switch mode {
        case .speed, .security:
            // Every line carries traffic, but each connection and each call
            // stays on one line. Spraying a call's packets across lines with
            // different delays is what made voices sound robotic.
            scheduler = .wlbUdpPin
        case .calls:
            scheduler = .minrtt
            redundant = true
            // Every outgoing UDP packet is copied onto every line (an empty
            // list means all UDP). Call audio rides on ports nobody can list
            // ahead of time (SIP's RTP, WhatsApp, FaceTime), so copy them all.
            redundantPorts = []
        case .money: scheduler = .failover
        }
        SplitSettings(scheduler: scheduler, redundantEnabled: redundant, redundantPorts: redundantPorts,
                      redundantPortsMalformed: false).merged(into: &d)
        ReorderSettings(enabled: engine.reorderQUIC && mode != .calls,
                        profile: ReorderSettings.profileCellularBond, ports: [443]).merged(into: &d)
        // Locations reached through your server exit via another VPN, and the
        // TCP lane would leave from the server itself: keep it off there.
        HybridSettings(enabled: engine.hybridTCP && exit.relayed != true,
                       tcpMode: HybridSettings.modeAuto).merged(into: &d)
        ProtectionSettings(killSwitch: mode == .security, autoReconnect: engine.autoReconnect).merged(into: &d)
        PacketSizeSettings(pmtud: false).merged(into: &d)
        PathPolicy(wifi: lines.wifi, cellular: lines.cellular, backup: [.cellular]).merged(into: &d)

        var bt = BondtunTunnelConfig()
        let active = rules.filter { $0.enabled }
        if mode != .security {
            bt.directCIDRs = active.filter { $0.kind == .ipRange && $0.action == .direct }
                .compactMap { CIDR.normalize($0.value) }
            bt.directDomains = active.filter { ($0.kind == .domain || $0.kind == .domainSuffix) && $0.action == .direct }
                .map { $0.value.trimmingCharacters(in: .whitespaces).lowercased() }
            if mode == .money && !bt.directCIDRs.contains("17.0.0.0/8") {
                bt.directCIDRs.append("17.0.0.0/8")   // Apple Pay, Wallet, iCloud
            }
        }
        bt.rejectCIDRs = active.filter { $0.kind == .ipRange && $0.action == .block }
            .compactMap { CIDR.normalize($0.value) }
        bt.rejectDomains = active.filter { ($0.kind == .domain || $0.kind == .domainSuffix) && $0.action == .block }
            .map { $0.value.trimmingCharacters(in: .whitespaces).lowercased() }
        bt.dns = engine.dns.isEmpty ? ["1.1.1.1", "1.0.0.1"] : engine.dns
        bt.teamKey = lines.teamKey
        bt.borrowLines = lines.borrow
        bt.shareCellular = lines.share
        bt.peers = lines.peers
        bt.deviceName = lines.deviceName.isEmpty ? "iPhone" : lines.deviceName
        bt.pathMTU = engine.packetSize.pathMTU
        bt.killSwitch = mode == .security
        bt.merged(into: &d)
        return d
    }
}

// MARK: - Storage

@MainActor
final class ConfigStore: ObservableObject {
    @Published var config: AppConfig {
        didSet { if config != oldValue { save() } }
    }

    private static let key = "bondtun.config.v4"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let c = try? JSONDecoder().decode(AppConfig.self, from: data) {
            config = c
        } else {
            config = AppConfig()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
