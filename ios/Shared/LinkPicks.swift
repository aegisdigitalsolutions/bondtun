// Which links to your other devices this one uses, chosen by hand in Lines →
// Links. The app keeps them and sends a change to the running tunnel, which
// applies it without reconnecting. They belong to this device, so they are not
// in the profile, which all devices share.
import Foundation

struct LinkPicks: Codable, Equatable {
    /// New links are used by themselves; off: only those switched on by hand.
    var auto = true
    /// Links switched on or off by hand, by `key`.
    var choices: [String: Bool] = [:]
    /// The line that carries everything while it works (a line name, see
    /// `device`); nil: all lines together, as the profile says.
    var main: String?
    /// The line that waits for it to fail; nil: every other line does.
    var backup: String?
    /// When they last changed (seconds since 1970): the newer set wins.
    var changed: Double = 0

    static func key(_ device: String, _ kind: LinkKind) -> String { "\(kind.rawValue)|\(device)" }

    /// Bluetooth is not borrowed over by itself: its internet joins as a line
    /// of its own already ([Lines] bluetooth), without the other phone's app.
    func uses(_ device: String, _ kind: LinkKind) -> Bool {
        choices[Self.key(device, kind)] ?? (auto && kind != .other)
    }

    mutating func set(_ device: String, _ kind: LinkKind, _ on: Bool, now: Double) {
        choices[Self.key(device, kind)] = on
        changed = now
    }

    /// The links chosen by hand: device and link.
    var chosen: [(device: String, kind: LinkKind)] {
        choices.keys.sorted().compactMap { k in
            let p = k.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard p.count == 2, let kind = LinkKind(rawValue: String(p[0])) else { return nil }
            return (String(p[1]), kind)
        }
    }

    // MARK: main and backup line

    enum Role { case together, main, backup, off }

    /// This device's own lines go by TransportKind ("wifi", "cellular").
    static func device(_ name: String) -> String { "device|\(name)" }

    /// Whether lines that can't be picked here (Bluetooth internet) may be
    /// used: not with both a main and a backup line picked.
    var usesOtherLines: Bool { main == nil || backup == nil || backup == main }

    func role(_ line: String) -> Role {
        guard let main else { return .together }
        if line == main { return .main }
        guard let backup, backup != main else { return .backup }
        if line == backup { return .backup }
        // both are other devices: this device's own lines still stand by, so
        // it is never left without one
        func own(_ l: String) -> Bool { TransportKind(rawValue: l) != nil }
        return own(line) && !own(main) && !own(backup) ? .backup : .off
    }

    /// Main and backup over the profile's own choice, in the settings the
    /// tunnel starts with. The failover scheduler does the switching, and the
    /// server is asked to follow it (server-scheduler).
    func merged(into d: inout [String: Any]) {
        d[Self.configKey] = try? JSONEncoder().encode(self)
        guard main != nil else { return }
        var split = SplitSettings(providerConfiguration: d)
        split.scheduler = .failover
        split.merged(into: &d)
        var policy = PathPolicy(providerConfiguration: d)
        policy.backup = []
        for kind in TransportKind.allCases {
            switch role(kind.rawValue) {
            case .main: policy[kind] = true
            case .backup:
                policy.backup.insert(kind)
                if backup == kind.rawValue { policy[kind] = true }
            case .off: policy[kind] = false
            case .together: break
            }
        }
        policy.merged(into: &d)
    }

    // MARK: kept on this device, and in the VPN settings the tunnel starts with

    static let configKey = "bt.linkPicks"
    private static let savedKey = "bondtun.links"

    /// Each side's own copy: the app's, or the tunnel's.
    static func saved() -> LinkPicks {
        UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode(LinkPicks.self, from: $0) } ?? LinkPicks()
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
    }

    /// The tunnel's start: what came with the VPN settings, or a later change it was sent.
    static func atStart(_ providerConfiguration: [String: Any]?) -> LinkPicks {
        let own = saved()
        guard let d = providerConfiguration?[configKey] as? Data,
              let given = try? JSONDecoder().decode(LinkPicks.self, from: d) else { return own }
        return given.changed >= own.changed ? given : own
    }

    // MARK: the message to the running tunnel

    /// Under its own key, so it never passes for another request, nor one for it.
    private struct Wire: Codable { let bondtunLinkPicks: LinkPicks }

    func encodeMessage() -> Data { (try? JSONEncoder().encode(Wire(bondtunLinkPicks: self))) ?? Data() }

    static func decodeMessage(_ data: Data) -> LinkPicks? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(Wire.self, from: data))?.bondtunLinkPicks
    }
}
