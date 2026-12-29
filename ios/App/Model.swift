// Bondtun app settings: what a profile holds (Profile.swift reads and writes
// the text), and how it becomes the tunnel's configuration when connecting.
import Foundation

// MARK: - Locations (exit servers)

struct Exit: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var flag: String = "🌐"
    var host: String
    var port: Int = 443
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
            return "Looks up the site and its www. address when you connect. With Go direct, Bondtun also notes the other addresses the site's apps use, and they go direct from the next connect."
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

    /// A name for a value that doesn't say what it is.
    var name: String? {
        kind == .ipRange && CIDR.normalize(value) == AppleRanges.v4 ? "Apple" : nil
    }

    /// What the rule covers, in small print under its name or value.
    var detail: String {
        guard name != nil else { return kind.tag }
        return action == .direct && enabled ? "Apple Pay, Wallet, push · \(value) + IPv6 push" : value
    }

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

    static let applePay: [Rule] = [Rule(kind: .ipRange, value: AppleRanges.v4, action: .direct)]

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


/// DNS server sets offered next to the dns-server setting.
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

// MARK: - Server links

/// Reads and writes mqvpn:// links (what `mqvpn-server-info` prints on the server).
enum ExitLink {
    /// One mqvpn://host:port?key=…&pin=… link. Bondtun's server also adds
    /// name=, flag= and relay=1 (a location it reaches through another VPN).
    static func parse(_ text: String, name: String = "") -> Exit? {
        // Terminals wrap long links and wrap them in quotes: drop both.
        var t = text.components(separatedBy: .whitespacesAndNewlines).joined()
        if let r = t.range(of: "mqvpn://", options: .caseInsensitive) { t = String(t[r.lowerBound...]) }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "'\"`<>,;"))
        guard let c = URLComponents(string: t), c.scheme?.lowercased() == "mqvpn",
              let host = c.host, !host.isEmpty else { return nil }
        let items = c.queryItems ?? []
        func value(_ n: String) -> String? {
            guard let v = items.first(where: { $0.name == n })?.value, !v.isEmpty else { return nil }
            return v
        }
        guard let key = value("key") else { return nil }
        let pin = value("pin") ?? ""
        let port = c.port ?? 443
        let shown = name.isEmpty ? (value("name") ?? host) : name
        return Exit(name: shown, flag: value("flag") ?? "🌐", host: host, port: port, key: key, pin: pin,
                    insecure: value("insecure") == "1",
                    relayed: value("relay") == "1" ? true : nil)
    }

    /// Every link in a pasted block (the server prints one per location).
    static func parseAll(_ text: String) -> [Exit] {
        let joined = text.components(separatedBy: .whitespacesAndNewlines).joined()
        return joined.components(separatedBy: "mqvpn://").dropFirst()
            .compactMap { $0.isEmpty ? nil : parse("mqvpn://" + $0) }
    }

    private static let safe = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: safe) ?? s
    }

    /// The link for a location, as a profile's [Location] line holds it.
    static func make(_ e: Exit) -> String {
        let host = e.host.contains(":") && !e.host.hasPrefix("[") ? "[\(e.host)]" : e.host
        var link = "mqvpn://\(host):\(e.port)?key=\(enc(e.key))"
        if !e.pin.isEmpty { link += "&pin=\(enc(e.pin))" }
        if e.flag != "🌐" && !e.flag.isEmpty { link += "&flag=\(enc(e.flag))" }
        if e.relayed == true { link += "&relay=1" }
        if e.insecure { link += "&insecure=1" }
        return link
    }
}

// MARK: - One profile's settings

extension Scheduler {
    init?(profileName: String) {
        switch profileName.lowercased() {
        case "minrtt": self = .minrtt
        case "wlb": self = .wlb
        case "wlb-udp-pin": self = .wlbUdpPin
        case "failover": self = .failover
        case "backup-fec": self = .backupFec
        default: return nil
        }
    }
}

/// Everything one profile holds. `values` has the [General], [Engine] and
/// [Lines] settings the profile sets (key ids from ProfileKeys, raw text as
/// written); anything it leaves out uses the table's default.
extension TestModeMessage {
    /// The numbers the tunnel should use now: the profile's, with the tried
    /// values over them. A value the profile would refuse is left out.
    static func live(_ config: AppConfig, trying values: [String: String]) -> TestModeMessage {
        var c = config
        for (id, value) in values {
            guard let key = ProfileKeys.byID[id], key.problem(value) == nil else { continue }
            c.set(id, value)
        }
        let d = c.providerConfiguration(for: Exit(name: "test", host: "192.0.2.1", key: "k"))
        return TestModeMessage(EngineTuning(providerConfiguration: d))
    }
}

struct AppConfig: Codable, Equatable {
    var values: [String: String] = [:]
    var rules: [Rule] = []
    var exits: [Exit] = []

    func isSet(_ id: String) -> Bool { values[id] != nil }

    /// The setting as text: the profile's value, else the default, else "".
    func string(_ id: String) -> String {
        (values[id] ?? ProfileKeys.byID[id]?.defaultValue ?? "").trimmingCharacters(in: .whitespaces)
    }

    func bool(_ id: String) -> Bool { ProfileKey.bool(string(id)) ?? false }

    /// nil when neither the profile nor the defaults give a number.
    func int(_ id: String) -> Int? { Int(string(id)) }

    func list(_ id: String) -> [String] { ProfileKey.split(string(id)) }

    /// Sets a setting; nil goes back to the default.
    mutating func set(_ id: String, _ value: String?) { values[id] = value }

    var currentExit: Exit? {
        let name = string(K.location)
        return exits.first { $0.name == name } ?? exits.first
    }

    mutating func select(_ exit: Exit) { values[K.location] = exit.name }

    /// The locations that can stand in for the one in use: on another server,
    /// and no countries (those leave from somewhere else on purpose).
    var backupChoices: [Exit] {
        guard let current = currentExit, current.relayed != true else { return [] }
        return exits.filter { $0.relayed != true && $0.host != current.host }
    }

    /// The backup server, when the profile names one that can be it.
    var backupExit: Exit? {
        let name = string(K.backupLocation)
        return name.isEmpty ? nil : backupChoices.first { $0.name == name }
    }

    /// Goes to the backup server by hand; the one in use becomes the backup,
    /// so the same button goes back.
    mutating func useBackup() {
        guard let current = currentExit, let backup = backupExit else { return }
        values[K.location] = backup.name
        values[K.backupLocation] = current.name
    }

    /// A name no other location has.
    func uniqueExitName(_ wanted: String, except id: UUID? = nil) -> String {
        let base = wanted.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "=", with: "-")
        var name = base.isEmpty ? "Server" : base
        var n = 2
        while exits.contains(where: { $0.name == name && $0.id != id }) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    /// Adds a location, or updates the one with the same address (keeping the
    /// name and flag you gave it unless the link brings its own).
    @discardableResult
    mutating func upsert(_ incoming: Exit) -> Exit {
        var exit = incoming
        if let i = exits.firstIndex(where: { $0.host == exit.host && $0.port == exit.port }) {
            let old = exits[i]
            exit.id = old.id
            if exit.name == exit.host { exit.name = old.name }
            if exit.flag == "🌐" { exit.flag = old.flag }
            exit.name = uniqueExitName(exit.name, except: exit.id)
            renamed(old.name, to: exit.name)
            exits[i] = exit
        } else {
            exit.name = uniqueExitName(exit.name)
            exits.append(exit)
        }
        return exit
    }

    /// Saves an edited location; a renamed one stays selected.
    mutating func update(_ edited: Exit) {
        guard let i = exits.firstIndex(where: { $0.id == edited.id }) else { return }
        var e = edited
        e.name = uniqueExitName(e.name, except: e.id)
        renamed(exits[i].name, to: e.name)
        exits[i] = e
    }

    /// Settings that name a location follow its new name.
    private mutating func renamed(_ old: String, to new: String) {
        guard old != new else { return }
        for id in [K.location, K.backupLocation] where string(id) == old { values[id] = new }
    }

    /// The [Lines] settings as the Lines screen edits them.
    var lines: LinesConfig {
        get {
            LinesConfig(wifi: string(K.wifi) != "off", cellular: string(K.cellular) != "off",
                        borrow: bool(K.borrow), share: bool(K.share), teamKey: string(K.teamKey),
                        deviceName: string(K.deviceName), peers: list(K.peers))
        }
        set {
            let old = lines
            // switching a line on keeps it as backup if it was one
            if newValue.wifi != old.wifi { values[K.wifi] = newValue.wifi ? "on" : "off" }
            if newValue.cellular != old.cellular { values[K.cellular] = newValue.cellular ? "on" : "off" }
            if newValue.borrow != old.borrow { values[K.borrow] = newValue.borrow ? "true" : "false" }
            if newValue.share != old.share { values[K.share] = newValue.share ? "true" : "false" }
            if newValue.teamKey != old.teamKey { values[K.teamKey] = newValue.teamKey }
            if newValue.deviceName != old.deviceName { values[K.deviceName] = newValue.deviceName }
            if newValue.peers != old.peers { values[K.peers] = newValue.peers.joined(separator: ", ") }
        }
    }

    /// DST-PORT …,BOOST rules that are on.
    var callPorts: [UInt16] {
        var out: [UInt16] = []
        for r in rules where r.enabled && r.kind == .port && r.action == .callBoost {
            if let p = UInt16(r.value.trimmingCharacters(in: .whitespaces)), !out.contains(p) { out.append(p) }
        }
        return out
    }

    /// iOS VPN options that live on the VPN configuration itself rather than
    /// in the tunnel (TunnelService applies them).
    struct SystemOptions: Equatable {
        var includeAllNetworks = false
        var excludeLocalNetworks = true
        var excludeAPNs = true
        var excludeCellularServices = true
        var excludeDeviceCommunication = true
        var enforceRoutes = false
        var disconnectOnSleep = false
        var onDemand = true
        var pauseOnWifi: [String] = []
        var pauseOnCellular = false
    }

    var systemOptions: SystemOptions {
        // kill-switch no longer turns on include-all-networks: with it on, iOS can
        // leave the phone with no internet until a restart (after an app update,
        // or a tunnel that stops badly). The kill switch is the tunnel holding
        // its routes while it reconnects (ProtectionSettings.killSwitch).
        SystemOptions(includeAllNetworks: bool(K.includeAllNetworks),
                      excludeLocalNetworks: bool(K.excludeLocalNetworks),
                      excludeAPNs: bool(K.excludeAPNs),
                      excludeCellularServices: bool(K.excludeCellularServices),
                      excludeDeviceCommunication: bool(K.excludeDeviceCommunication),
                      enforceRoutes: bool(K.enforceRoutes),
                      disconnectOnSleep: bool(K.disconnectOnSleep),
                      onDemand: bool(K.onDemand),
                      pauseOnWifi: list(K.pauseOnWifi),
                      pauseOnCellular: bool(K.pauseOnCellular))
    }

    /// The website name the tunnel shows in its opening handshake (sni), so
    /// the carrier sees an ordinary visit to that site. Only for a server link
    /// with the server's key (or insecure): the phone then checks the server by
    /// that key, so any name works. Without one it would check the server's
    /// certificate against this name and fail, so the server's address is used.
    func tunnelSiteName(for exit: Exit) -> String {
        let n = string(K.sni).trimmingCharacters(in: .whitespaces).lowercased()
        guard !n.isEmpty, ProfileKey.isHostName(n), !exit.pin.isEmpty || exit.insecure else { return "" }
        return n
    }

    /// The tunnel's configuration for this profile and location.
    func providerConfiguration(for exit: Exit) -> [String: Any] {
        var d: [String: Any] = [:]
        ServerSettings(host: exit.host, port: exit.port, serverName: tunnelSiteName(for: exit),
                       authKey: exit.key, insecure: exit.insecure, pin: exit.pin).merged(into: &d)
        if bool(K.autoSwitch), exit.id == currentExit?.id, let b = backupExit {
            BackupServerSettings(name: b.name, server: ServerSettings(
                host: b.host, port: b.port, serverName: tunnelSiteName(for: b),
                authKey: b.key, insecure: b.insecure, pin: b.pin)).merged(into: &d)
        }

        // Copied onto every line: copy-to-every-line, BOOST rule ports, and DNS with dns-boost.
        let copy = string(K.copyToEveryLine).lowercased()
        let allUDP = copy == "all-udp"
        var ports: [UInt16] = (copy == "off" || allUDP) ? [] : ProfileKey.split(copy).compactMap { UInt16($0) }
        for p in callPorts where !ports.contains(p) { ports.append(p) }
        if bool(K.dnsBoost) && !ports.contains(53) { ports.append(53) }
        let redundant = allUDP || !ports.isEmpty
        let copied = allUDP ? [] : Array(ports.prefix(SplitSettings.maxRedundantPorts))
        SplitSettings(scheduler: Scheduler(profileName: string(K.scheduler)) ?? .wlbUdpPin,
                      redundantEnabled: redundant, redundantPorts: copied,
                      redundantPortsMalformed: false).merged(into: &d)

        let reorderPorts = list(K.reorderPorts).compactMap { Int($0) }
        ReorderSettings(enabled: bool(K.reorder) && !reorderPorts.isEmpty,
                        profile: string(K.reorderProfile) == "fiber-lte" ? ReorderSettings.profileFiberLTE
                                                                          : ReorderSettings.profileCellularBond,
                        ports: reorderPorts).merged(into: &d)
        // Locations reached through your server exit via another VPN, and the
        // TCP lane would leave from the server itself: it stays off there.
        // Faxe Tun needs the lane, so it turns it on (raw means no lane: auto
        // instead); through your server it runs as Bond Tun.
        let faxe = string(K.mode).lowercased() == "faxe-tun" && exit.relayed != true
        var laneMode = ["stream": HybridSettings.modeStream, "raw": HybridSettings.modeRaw][string(K.tcpLaneMode)]
            ?? HybridSettings.modeAuto
        if faxe && laneMode == HybridSettings.modeRaw { laneMode = HybridSettings.modeAuto }
        HybridSettings(enabled: (bool(K.tcpLane) || faxe) && exit.relayed != true, tcpMode: laneMode).merged(into: &d)
        let kill = bool(K.killSwitch)
        ProtectionSettings(killSwitch: kill, autoReconnect: bool(K.autoReconnect),
                           goDirectAfterSec: int(K.goDirectAfter) ?? 0).merged(into: &d)
        PacketSizeSettings(pmtud: bool(K.pmtud)).merged(into: &d)
        var backup: Set<TransportKind> = []
        if string(K.wifi) == "backup" { backup.insert(.wifi) }
        if string(K.cellular) == "backup" { backup.insert(.cellular) }
        PathPolicy(wifi: string(K.wifi) != "off", cellular: string(K.cellular) != "off",
                   backup: backup).merged(into: &d)

        var bt = BondtunTunnelConfig()
        let active = rules.filter { $0.enabled }
        bt.directCIDRs = active.filter { $0.kind == .ipRange && $0.action == .direct }
            .compactMap { CIDR.normalize($0.value) }
        bt.directDomains = active.filter { ($0.kind == .domain || $0.kind == .domainSuffix) && $0.action == .direct }
            .map { $0.value.trimmingCharacters(in: .whitespaces).lowercased() }
        bt.directSuffixes = active.filter { $0.kind == .domainSuffix && $0.action == .direct }
            .map { $0.value.trimmingCharacters(in: .whitespaces).lowercased() }
        bt.rejectCIDRs = active.filter { $0.kind == .ipRange && $0.action == .block }
            .compactMap { CIDR.normalize($0.value) }
        bt.rejectDomains = active.filter { ($0.kind == .domain || $0.kind == .domainSuffix) && $0.action == .block }
            .map { $0.value.trimmingCharacters(in: .whitespaces).lowercased() }
        let dns = list(K.dnsServer)
        bt.dns = dns.isEmpty ? ["1.1.1.1", "1.0.0.1"] : dns
        bt.teamKey = string(K.teamKey)
        bt.borrowLines = bool(K.borrow)
        bt.shareCellular = bool(K.share)
        bt.peers = list(K.peers)
        let name = string(K.deviceName)
        bt.deviceName = name.isEmpty ? "iPhone" : name
        bt.pathMTU = int(K.pathMTU) ?? 0
        bt.bluetooth = string(K.bluetooth) != "off"
        bt.awareLines = AwareRole(rawValue: string(K.awareLines))
        bt.borrowedAsBackup = string(K.borrowedLines) == "backup"
        bt.borrowedLagLimitMs = int(K.borrowedLagLimit) ?? 1000
        bt.killSwitch = kill
        bt.merged(into: &d)

        var t = EngineTuning()
        t.ipv6 = bool(K.ipv6)
        t.reconnectInterval = int(K.reconnectInterval) ?? 5
        t.logLevel = ["debug": 0, "info": 1, "warn": 2, "error": 3][string(K.logLevel)]
        t.congestion = ["bbr2": 0, "bbr": 1, "cubic": 2, "none": 3][string(K.congestion)]
        t.serverScheduler = bool(K.serverScheduler)
        t.bbr2FastConvergence = isSet(K.bbr2FastConvergence) ? bool(K.bbr2FastConvergence) : nil
        t.bbr2RttvarCompensation = isSet(K.bbr2RttvarCompensation) ? bool(K.bbr2RttvarCompensation) : nil
        t.reorderMaxWaitMs = int(K.reorderMaxWait)
        t.tcpLaneMaxFlows = int(K.tcpLaneMaxFlows) ?? 64
        t.tcpLaneIdleSec = int(K.tcpLaneIdle) ?? 300
        t.reinjection = ["off": 0, "deadline": 1, "idle": 2][string(K.reinjection)]
        t.downloadLimitBytesPerSec = int(K.downloadLimit).map { EngineTuning.rate($0, times: 125_000) }
        t.multipath = bool(K.multipath)
        t.tunMTU = int(K.tunMTU)
        t.uploadQueuePackets = int(K.uploadQueue)
        t.fairQueueBytes = int(K.fairQueueKB).map { EngineTuning.times($0, 1024) }
        t.holdLimitMB = int(K.holdLimit)
        t.deadAfterSec = int(K.deadAfter)
        t.callLine = ["auto": 0, "cellular": 1, "wifi": 2, "borrowed": 3, "off": 4][string(K.callLine)] ?? 1
        t.rescueUploads = bool(K.rescueUploads)
        t.thinConfirmations = bool(K.thinConfirmations)
        t.memoryGuardMB = int(K.memoryGuard)
        t.uploadLimitBps = int(K.uploadLimit).flatMap { $0 > 0 ? EngineTuning.rate($0, times: 1_000_000) : nil }
        t.followPercent = int(K.followPercent).flatMap { $0 > 0 ? $0 : nil }
        t.followWindowMs = int(K.followWindow) ?? 1000
        t.followStartBps = EngineTuning.rate(int(K.followStart) ?? 10, times: 1_000_000)
        t.uploadBurstBytes = EngineTuning.times(int(K.uploadBurst) ?? 64, 1024)
        // [BBR2] / [BBR]: only the numbers set; the rest keep the protocol's.
        for (section, algo) in [("BBR2", "bbr2"), ("BBR", "bbr")] {
            for key in ProfileKeys.keys(in: section) where isSet(key.id) {
                let v = string(key.id)
                guard key.problem(v) == nil else { continue }
                switch key.kind {
                case .bool:
                    t.ccValues["\(algo).\(key.name)"] = bool(key.id) ? 1 : 0
                case .decimals:
                    for (i, item) in ProfileKey.split(v).enumerated() {
                        if let d = Double(item) { t.ccValues["\(algo).pacing-gain-\(i + 1)"] = d }
                    }
                default:
                    if let d = Double(v) { t.ccValues["\(algo).\(key.name)"] = d }
                }
            }
        }
        if faxe {
            // As typed: iOS refuses a tunnel it can't take, and the tunnel
            // then falls back to 1280 (PacketTunnelProvider).
            t.faxeMTU = int(K.faxeMTU) ?? EngineTuning.iPhoneFaxeMTU
        }
        t.merged(into: &d)
        return d
    }
}
