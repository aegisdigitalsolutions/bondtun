// Bondtun profiles: Surge-style text files.
//
//   [General] / [Engine] / [Lines]   key = value settings (ProfileKeys.swift)
//   [Rule]                           TYPE,VALUE,POLICY lines
//   [Location]                       Name = mqvpn://… lines
//   #!MANAGED-CONFIG <url> interval=<seconds>   first line: updates itself
//
// Reading is lenient: a bad line becomes a diagnostic and the setting keeps
// its default. Writing changes only the lines that changed, so your notes,
// order and spacing survive edits made on the settings screens.
import Foundation

struct ProfileDiagnostic: Identifiable, Equatable {
    /// 1-based line number; 0 = the profile as a whole.
    let line: Int
    let message: String
    let isError: Bool
    var id: String { "\(line)|\(message)" }
}

struct ManagedInfo: Equatable {
    let url: URL
    /// Seconds between updates.
    let interval: TimeInterval
}

// MARK: - The text, line by line

struct ProfileDocument {
    var lines: [String]

    init(_ text: String) {
        lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    var text: String { lines.joined(separator: "\n") }

    struct Section {
        let name: String          // as written, without brackets; "" before the first header
        let header: Int           // index of the [Header] line, -1 for the preamble
        let body: Range<Int>      // lines after the header up to the next one
    }

    func sections() -> [Section] {
        var out: [Section] = []
        var name = ""
        var header = -1
        for (i, l) in lines.enumerated() {
            if let n = Self.headerName(l) {
                out.append(Section(name: name, header: header, body: (header + 1)..<i))
                name = n
                header = i
            }
        }
        out.append(Section(name: name, header: header, body: (header + 1)..<lines.count))
        return out
    }

    static func trimmed(_ l: String) -> String { l.trimmingCharacters(in: .whitespaces) }

    static func headerName(_ l: String) -> String? {
        let t = trimmed(l)
        guard t.hasPrefix("["), t.hasSuffix("]"), t.count > 2 else { return nil }
        return String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    static func isComment(_ l: String) -> Bool {
        let t = trimmed(l)
        return t.hasPrefix("#") || t.hasPrefix(";") || t.hasPrefix("//")
    }

    /// The text of a comment line without its marker.
    static func uncommented(_ l: String) -> String {
        var t = trimmed(l)
        if t.hasPrefix("//") { t.removeFirst(2) } else if t.hasPrefix("#") || t.hasPrefix(";") { t.removeFirst() }
        return trimmed(t)
    }

    /// "key = value" (value without a trailing " # note").
    static func keyValue(_ l: String) -> (key: String, value: String)? {
        guard let eq = l.firstIndex(of: "=") else { return nil }
        let key = trimmed(String(l[..<eq]))
        guard !key.isEmpty, !key.contains(" "), !key.contains(",") else { return nil }
        var value = String(l[l.index(after: eq)...])
        if let r = value.range(of: #"\s+#\s.*$"#, options: .regularExpression) { value.removeSubrange(r) }
        return (key.lowercased(), trimmed(value))
    }

    private func keyOf(_ l: String) -> String? {
        Self.isComment(l) ? nil : Self.keyValue(l)?.key
    }

    private func commentedKeyOf(_ l: String) -> String? {
        Self.isComment(l) ? Self.keyValue(Self.uncommented(l))?.key : nil
    }

    private static let order = ["general", "engine", "lines", "bbr2", "bbr", "rule", "location"]

    /// Where a new [section] goes: before the first existing section that
    /// comes after it in the usual order, otherwise at the end.
    private func insertionPoint(for section: String) -> Int {
        let rank = Self.order.firstIndex(of: section.lowercased()) ?? Self.order.count
        for s in sections() where s.header >= 0 {
            if let r = Self.order.firstIndex(of: s.name.lowercased()), r > rank { return s.header }
        }
        return lines.count
    }

    private mutating func addSection(_ section: String, body: [String]) {
        let at = insertionPoint(for: section)
        var block = ["[\(section)]"] + body + [""]
        if at > 0, !Self.trimmed(lines[at - 1]).isEmpty { block.insert("", at: 0) }
        if at == lines.count, let last = lines.last, Self.trimmed(last).isEmpty { block.removeLast() }
        lines.insert(contentsOf: block, at: at)
    }

    /// Sets `key` in `section`, or turns its line into a note when `value` is nil.
    mutating func set(section: String, key: String, value: String?) {
        let low = key.lowercased()
        guard let s = sections().last(where: { $0.header >= 0 && $0.name.lowercased() == section.lowercased() }) else {
            if let value { addSection(section, body: ["\(key) = \(value)"]) }
            return
        }
        // the line that counts is the last one (later lines win when reading)
        if let i = s.body.reversed().first(where: { keyOf(lines[$0]) == low }) {
            let indent = String(lines[i].prefix(while: { $0 == " " || $0 == "\t" }))
            lines[i] = value.map { "\(indent)\(key) = \($0)" } ?? "\(indent)# \(Self.trimmed(lines[i]))"
            return
        }
        guard let value else { return }
        if let i = s.body.first(where: { commentedKeyOf(lines[$0]) == low }) {
            lines[i] = "\(key) = \(value)"
            return
        }
        var at = s.header + 1
        for i in s.body where !Self.trimmed(lines[i]).isEmpty { at = i + 1 }
        lines.insert("\(key) = \(value)", at: at)
    }

    /// Replaces a section's lines with `body`, keeping the lines `keep` accepts first.
    mutating func replaceBody(section: String, with body: [String], keep: (String) -> Bool) {
        guard let s = sections().last(where: { $0.header >= 0 && $0.name.lowercased() == section.lowercased() }) else {
            if !body.isEmpty { addSection(section, body: body) }
            return
        }
        let kept = s.body.map { lines[$0] }.filter { !Self.trimmed($0).isEmpty && keep($0) }
        let isLast = s.body.upperBound == lines.count
        lines.replaceSubrange(s.body, with: kept + body + (isLast ? [] : [""]))
    }
}

// MARK: - Rules and locations as lines

enum ProfileLines {
    static func policy(_ a: RuleAction) -> String {
        switch a {
        case .direct: return "DIRECT"
        case .block: return "REJECT"
        case .callBoost: return "BOOST"
        }
    }

    static func ruleLine(_ r: Rule) -> String {
        let v = r.value.trimmingCharacters(in: .whitespaces)
        let tag = (r.kind == .ipRange && v.contains(":")) ? "IP-CIDR6" : r.kind.tag
        let line = "\(tag),\(v),\(policy(r.action))"
        return r.enabled ? line : "# \(line)"
    }

    /// nil: not a rule. .failure: looks like a rule but is wrong.
    static func parseRule(_ text: String) -> Result<Rule, RuleError>? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 3 else { return nil }
        let kind: RuleKind
        switch parts[0].uppercased() {
        case "DOMAIN-SUFFIX": kind = .domainSuffix
        case "DOMAIN": kind = .domain
        case "IP-CIDR", "IP-CIDR6": kind = .ipRange
        case "DST-PORT", "DEST-PORT", "PORT": kind = .port
        default: return nil
        }
        let action: RuleAction
        switch parts[2].uppercased() {
        case "DIRECT": action = .direct
        case "REJECT", "BLOCK", "REJECT-DROP", "REJECT-TINYGIF", "REJECT-NO-DROP": action = .block
        case "BOOST", "CALL-BOOST": action = .callBoost
        default:
            return .failure(RuleError("policy \(parts[2]) isn't one Bondtun has: use DIRECT, REJECT or BOOST"))
        }
        guard kind.actions.contains(action) else {
            return .failure(RuleError(kind == .port ? "DST-PORT rules take BOOST"
                                                    : "\(kind.tag) rules take DIRECT or REJECT"))
        }
        if let p = Rule.problem(kind: kind, value: parts[1]) { return .failure(RuleError(p)) }
        return .success(Rule(kind: kind, value: parts[1], action: action))
    }

    struct RuleError: Error { let message: String; init(_ m: String) { message = m } }

    static func locationLine(_ e: Exit) -> String {
        "\(e.name.replacingOccurrences(of: "=", with: "-")) = \(ExitLink.make(e))"
    }
}

extension UUID {
    /// The same text always gives the same id (lists keep their rows across reloads).
    static func stable(_ text: String) -> UUID {
        let b = SHA256Small.hash(Array(text.utf8))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

// MARK: - Reading and writing

enum ProfileCodec {
    struct Parsed {
        var config: AppConfig
        var diagnostics: [ProfileDiagnostic]
        var managed: ManagedInfo?
    }

    static func managedInfo(_ text: String) -> ManagedInfo? {
        let first = text.prefix(while: { $0 != "\n" && $0 != "\r" })
        guard first.hasPrefix("#!MANAGED-CONFIG") else { return nil }
        let parts = first.split(separator: " ").map(String.init)
        guard parts.count >= 2, let url = URL(string: parts[1]),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        var interval: TimeInterval = 86400
        for p in parts.dropFirst(2) where p.lowercased().hasPrefix("interval=") {
            if let n = TimeInterval(p.dropFirst("interval=".count)), n >= 60 { interval = n }
        }
        return ManagedInfo(url: url, interval: interval)
    }

    static func parse(_ text: String) -> Parsed {
        let doc = ProfileDocument(text)
        var config = AppConfig()
        var diags: [ProfileDiagnostic] = []
        func warn(_ i: Int, _ m: String) { diags.append(ProfileDiagnostic(line: i + 1, message: m, isError: false)) }
        func fail(_ i: Int, _ m: String) { diags.append(ProfileDiagnostic(line: i + 1, message: m, isError: true)) }

        for s in doc.sections() {
            let section = s.name.lowercased()
            if s.header < 0 {
                for i in s.body where !ProfileDocument.trimmed(doc.lines[i]).isEmpty && !ProfileDocument.isComment(doc.lines[i]) {
                    warn(i, "This line is outside any [section], so it's ignored.")
                }
                continue
            }
            switch section {
            case "general", "engine", "lines", "bbr2", "bbr":
                var seen: Set<String> = []
                for i in s.body {
                    let l = doc.lines[i]
                    if ProfileDocument.trimmed(l).isEmpty || ProfileDocument.isComment(l) { continue }
                    guard let kv = ProfileDocument.keyValue(l) else {
                        fail(i, "Expected  setting = value")
                        continue
                    }
                    let id = "\(section).\(kv.key)"
                    guard let key = ProfileKeys.byID[id] else {
                        warn(i, "Bondtun doesn't have a \(kv.key) setting in [\(s.name)], so it's ignored.")
                        continue
                    }
                    if let p = key.problem(kv.value) {
                        fail(i, "\(p). Using the default instead.")
                        continue
                    }
                    if let note = key.unusual(kv.value) { warn(i, "\(kv.key): \(note)") }
                    if !seen.insert(id).inserted { warn(i, "\(kv.key) is set twice; this later one is used.") }
                    config.values[id] = kv.value
                }
            case "rule":
                var n = 0
                for i in s.body {
                    let l = doc.lines[i]
                    let t = ProfileDocument.trimmed(l)
                    if t.isEmpty { continue }
                    let comment = ProfileDocument.isComment(l)
                    let body = comment ? ProfileDocument.uncommented(l) : t
                    switch ProfileLines.parseRule(body) {
                    case .success(var r)?:
                        r.enabled = !comment
                        r.id = UUID.stable("rule|\(n)|\(body)")
                        n += 1
                        config.rules.append(r)
                    case .failure(let e)?:
                        if !comment { fail(i, e.message) }
                    case nil:
                        if !comment { fail(i, "Not a rule. Rules look like  DOMAIN-SUFFIX,chase.com,DIRECT") }
                    }
                }
            case "location":
                for i in s.body {
                    let l = doc.lines[i]
                    if ProfileDocument.trimmed(l).isEmpty || ProfileDocument.isComment(l) { continue }
                    guard let eq = l.firstIndex(of: "=") else {
                        fail(i, "Expected  Name = mqvpn://…")
                        continue
                    }
                    let name = ProfileDocument.trimmed(String(l[..<eq]))
                    let link = ProfileDocument.trimmed(String(l[l.index(after: eq)...]))
                    guard !name.isEmpty, var exit = ExitLink.parse(link, name: name) else {
                        fail(i, "Not a server link. It should look like  Miami = mqvpn://1.2.3.4:443?key=…")
                        continue
                    }
                    if config.exits.contains(where: { $0.name == name }) {
                        warn(i, "There is already a location named \(name); this one is skipped.")
                        continue
                    }
                    exit.id = UUID.stable("location|\(name)")
                    config.exits.append(exit)
                }
            default:
                warn(s.header, "Bondtun doesn't use a [\(s.name)] section, so it's ignored.")
            }
        }

        let wanted = config.string(K.location)
        if !wanted.isEmpty, !config.exits.contains(where: { $0.name == wanted }) {
            diags.append(ProfileDiagnostic(line: 0, message: "location: there is no [Location] named \(wanted), so the first one is used.", isError: false))
        }
        let backup = config.string(K.backupLocation)
        if !backup.isEmpty, config.backupExit == nil, backup != config.currentExit?.name {
            diags.append(ProfileDiagnostic(line: 0, message: "backup-location: \(backup) can't be the backup. It has to be a [Location] on a different server, and not one of the countries.", isError: false))
        }
        if config.exits.isEmpty {
            diags.append(ProfileDiagnostic(line: 0, message: "No [Location] yet: add your server's link in the Location tab.", isError: false))
        }
        return Parsed(config: config, diagnostics: diags, managed: managedInfo(text))
    }

    /// `text` with what changed between `old` and `new` written in.
    static func write(config new: AppConfig, previous old: AppConfig, into text: String) -> String {
        var doc = ProfileDocument(text)
        for key in ProfileKeys.all where new.values[key.id] != old.values[key.id] {
            doc.set(section: key.section, key: key.name, value: new.values[key.id])
        }
        if new.rules != old.rules {
            doc.replaceBody(section: "Rule", with: new.rules.map(ProfileLines.ruleLine)) { l in
                // keep notes that aren't switched-off rules
                ProfileDocument.isComment(l) && ProfileLines.parseRule(ProfileDocument.uncommented(l)) == nil
            }
        }
        if new.exits != old.exits {
            doc.replaceBody(section: "Location", with: new.exits.map(ProfileLines.locationLine)) { l in
                ProfileDocument.isComment(l)
            }
        }
        return doc.text
    }

    // MARK: Capped Wi-Fi, removed

    /// Profiles saved by the capped-Wi-Fi builds (PR 82, now removed) say
    /// wifi = auto or lane and have a capped-gateways line. Back to plain
    /// wifi = on with no capped-gateways; every other line stays as it is.
    static func dropCappedWifi(_ text: String) -> String {
        let note = "Use this phone's Wi-Fi as a line. backup: with scheduler failover or backup-fec, it waits until the others fail."
        var section = ""
        var out: [String] = []
        for l in text.components(separatedBy: "\n") {
            if let h = ProfileDocument.headerName(l) { section = h.lowercased() }
            if section == "lines" {
                let t = ProfileDocument.trimmed(l)
                let kv = ProfileDocument.keyValue(l)
                if let kv, kv.key.lowercased() == "capped-gateways" { continue }
                if t.hasPrefix("# Wi-Fi networks with a data cap") { continue }
                if t.hasPrefix("# Use this phone's Wi-Fi as a line. auto:"), let hash = l.firstIndex(of: "#") {
                    out.append(String(l[..<hash]) + "# " + note)
                    continue
                }
                if let kv, kv.key.lowercased() == "wifi",
                   ["auto", "lane"].contains(ProfileDocument.trimmed(kv.value).lowercased()),
                   let at = l.range(of: kv.key, options: .caseInsensitive) {
                    out.append(String(l[..<at.lowerBound]) + "wifi = on")
                    continue
                }
            }
            out.append(l)
        }
        return out.joined(separator: "\n")
    }

    // MARK: Profiles from a link

    /// Settings that belong to this phone rather than to a shared profile,
    /// including its Bond Tun / Faxe Tun and Stay connected choices.
    static let deviceKeys = [K.location, K.backupLocation, K.autoSwitch, K.teamKey, K.deviceName, K.peers, K.mode, K.faxeMTU,
                             K.holdLimit, K.memoryGuard, K.onDemand,
                             K.callLine, K.bluetooth, K.rescueUploads, K.thinConfirmations, K.wifiAware, K.awareLines]
        + ProfileKeys.keys(in: "BBR2").map(\.id) + ProfileKeys.keys(in: "BBR").map(\.id)

    /// A profile downloaded from a link keeps this phone's own parts where the
    /// download leaves them out (or empty): its [Location] lines, and the
    /// location in use, the backup server and its switch, team key, device name, peers, Bond Tun / Faxe Tun,
    /// hold-limit, memory-guard, the switches that turn a part off (on-demand,
    /// call-line, bluetooth, rescue-uploads, thin-confirmations, wifi-aware, wifi-aware-lines) and its
    /// [BBR2] / [BBR] numbers.
    /// Profiles kept at a link therefore never need to hold server keys.
    static func keepLocal(remote: String, local: String) -> String {
        let r = parse(remote).config
        let l = parse(local).config
        var doc = ProfileDocument(remote)
        if r.exits.isEmpty && !l.exits.isEmpty {
            doc.replaceBody(section: "Location", with: l.exits.map(ProfileLines.locationLine)) { line in
                ProfileDocument.isComment(line)
            }
        }
        for id in deviceKeys where (r.values[id] ?? "").isEmpty {
            if let v = l.values[id], !v.isEmpty, let key = ProfileKeys.byID[id] {
                doc.set(section: key.section, key: key.name, value: v)
            }
        }
        return doc.text
    }

    /// Profiles written before on-demand was on by default list it as "false"
    /// because every setting was listed, not because anyone chose it. That
    /// line goes back to the default, once (ProfileStore); a choice made
    /// after that stays.
    static func dropOldOnDemandDefault(_ text: String) -> String {
        let old = parse(text).config
        guard old.isSet(K.onDemand), !old.bool(K.onDemand) else { return text }
        var new = old
        new.set(K.onDemand, nil)
        return write(config: new, previous: old, into: text)
    }

    // MARK: The full default profile

    static let ruleNotes = [
        "# TYPE,VALUE,POLICY. Types: DOMAIN-SUFFIX (a site and its subdomains), DOMAIN, IP-CIDR, DST-PORT.",
        "# Policies: DIRECT (skips your server, uses this phone's own internet), REJECT (blocked),",
        "# BOOST (DST-PORT only: copied onto every line). Put # in front of a rule to switch it off.",
    ]
    static let locationNotes = [
        "# Name = mqvpn://… (paste your server's links in the Location tab; [General] location picks one).",
    ]

    static func example(_ key: ProfileKey) -> String {
        switch key.name {
        case "log-level": return "info"
        case "bbr2-fast-convergence", "bbr2-rttvar-compensation": return "true"
        case "reinjection": return "off"
        case "download-limit-mbps", "tun-mtu", "upload-limit-mbps", "follow-percent": return "0"
        default: return key.protocolValue ?? ""
        }
    }

    /// Every setting with its note; advanced ones are listed as notes until you set them.
    static func template(rules: [Rule] = RulePresets.calls, exits: [Exit] = []) -> String {
        var out = [
            "# Bondtun profile",
            "# Change any value and save; changes apply on their own while connected.",
            "# Lines starting with # are notes. Delete a setting's line (or put # in front) to use its default.",
            "",
        ]
        for section in ProfileKeys.sections {
            out.append("[\(section)]")
            for key in ProfileKeys.keys(in: section) {
                out.append("# \(key.note)")
                if key.advanced || key.defaultValue == nil && key.id != K.location && key.id != K.backupLocation {
                    out.append("# \(key.name) = \(key.defaultValue ?? example(key))")
                } else {
                    out.append("\(key.name) = \(key.defaultValue ?? "")")
                }
            }
            out.append("")
        }
        out.append("[Rule]")
        out += ruleNotes
        out += rules.map(ProfileLines.ruleLine)
        out.append("")
        out.append("[Location]")
        out += locationNotes
        out += exits.map(ProfileLines.locationLine)
        out.append("")
        return out.joined(separator: "\n")
    }

    /// A full profile holding `config`'s settings, rules and locations.
    static func render(_ config: AppConfig) -> String {
        let base = template(rules: config.rules, exits: config.exits)
        var start = parse(base).config
        start.rules = config.rules
        start.exits = config.exits
        var target = start
        for (k, v) in config.values { target.values[k] = v }
        return write(config: target, previous: start, into: base)
    }

    // MARK: Settings saved by the app before profiles (v4)

    static func migrate(_ old: LegacyConfigV4) -> String {
        var c = AppConfig()
        // unique names: profiles find locations by name
        for var e in old.exits ?? [] {
            var name = e.name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "=", with: "-")
            if name.isEmpty { name = e.host }
            var n = 2
            let base = name
            while c.exits.contains(where: { $0.name == name }) { name = "\(base) \(n)"; n += 1 }
            e.name = name
            c.exits.append(e)
        }
        c.rules = old.rules ?? RulePresets.calls
        if let id = old.activeExit, let i = old.exits?.firstIndex(where: { $0.id == id }), i < c.exits.count {
            c.values[K.location] = c.exits[i].name
        }
        switch old.mode {
        case "calls":
            c.values[K.scheduler] = "minrtt"
            c.values[K.copyToEveryLine] = "all-udp"
            c.values[K.reorder] = "false"
        case "money":
            c.values[K.scheduler] = "failover"
            c.values[K.cellular] = "backup"
            if !c.rules.contains(where: { $0.kind == .ipRange && $0.value == "17.0.0.0/8" }) {
                c.rules.append(Rule(kind: .ipRange, value: "17.0.0.0/8", action: .direct))
            }
        case "security":
            c.values[K.killSwitch] = "true"
        default:
            break
        }
        if let l = old.lines {
            if l.wifi == false { c.values[K.wifi] = "off" }
            if l.cellular == false && old.mode != "money" { c.values[K.cellular] = "off" }
            if let b = l.borrow { c.values[K.borrow] = b ? "true" : "false" }
            if let s = l.share { c.values[K.share] = s ? "true" : "false" }
            if let k = l.teamKey, !k.isEmpty { c.values[K.teamKey] = k }
            if let d = l.deviceName, !d.isEmpty { c.values[K.deviceName] = d }
            if let p = l.peers, !p.isEmpty { c.values[K.peers] = p.joined(separator: ", ") }
        }
        if let e = old.engine {
            if let d = e.dns, !d.isEmpty, d.allSatisfy(ProfileKey.isIP) { c.values[K.dnsServer] = d.joined(separator: ", ") }
            if let b = e.dnsBoostSetting { c.values[K.dnsBoost] = b ? "true" : "false" }
            if e.reorderQUIC == false { c.values[K.reorder] = "false" }
            if e.autoReconnect == false { c.values[K.autoReconnect] = "false" }
            if e.tcpLaneSetting == true { c.values[K.tcpLane] = "true" }
            switch e.packetSize {
            case "safe": c.values[K.pathMTU] = "1350"
            case "small": c.values[K.pathMTU] = "1300"
            default: break
            }
        }
        return render(c)
    }
}

/// The settings the app saved before profiles existed (only read once, to
/// build the first profile).
struct LegacyConfigV4: Decodable {
    struct Lines: Decodable {
        var wifi: Bool?
        var cellular: Bool?
        var borrow: Bool?
        var share: Bool?
        var teamKey: String?
        var deviceName: String?
        var peers: [String]?
    }
    struct Engine: Decodable {
        var tcpLaneSetting: Bool?
        var reorderQUIC: Bool?
        var packetSize: String?
        var autoReconnect: Bool?
        var dns: [String]?
        var dnsBoostSetting: Bool?
    }
    var mode: String?
    var exits: [Exit]?
    var activeExit: UUID?
    var rules: [Rule]?
    var lines: Lines?
    var engine: Engine?
}
