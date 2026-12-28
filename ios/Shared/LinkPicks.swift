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
    /// When they last changed (seconds since 1970): the newer set wins.
    var changed: Double = 0

    static func key(_ device: String, _ kind: LinkKind) -> String { "\(kind.rawValue)|\(device)" }

    /// Bluetooth is never used by itself: a line that slow, bonded like any
    /// other, held downloads on the fast lines back in simulation.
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
