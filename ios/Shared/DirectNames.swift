// What "Go direct" rules cover beyond their own text. Pure Swift, so CI tests
// it (ios/Tests/main.swift).
//
// Apple: the ready-made rule is 17.0.0.0/8, Apple's IPv4 addresses. Its push
// service has IPv6 addresses too, which the rule alone left in the tunnel,
// where IPv6 is dropped unless the profile turns it on.
//
// Websites (DOMAIN-SUFFIX): the tunnel looks up only the name and its www. as
// it starts, but an app asks for names of its own (an API, a login page), and
// often gets other addresses than that lookup did. DirectNames reads the DNS
// answers coming out of the tunnel and keeps the addresses of names under a
// rule. iOS takes new routes only by resetting the tunnel's interface, so
// they are used from the next connect or reconnect, never in the middle.
import Foundation

enum AppleRanges {
    static let v4 = "17.0.0.0/8"
    /// Apple's push service over IPv6 (support.apple.com/102266).
    static let pushV6 = ["2620:149:a44::/48", "2403:300:a42::/48", "2403:300:a51::/48", "2a01:b740:a42::/48"]

    /// "Go direct" ranges with Apple's IPv6 push ranges added where Apple's
    /// IPv4 range is one of them. Done as the tunnel starts, so profiles made
    /// before this get it too.
    static func completed(_ cidrs: [String]) -> [String] {
        guard cidrs.contains(v4) else { return cidrs }
        return cidrs + pushV6.filter { !cidrs.contains($0) }
    }
}

/// Tick thread only, once the engine runs.
final class DirectNames {
    struct Known: Codable, Equatable {
        var rule: String      // the DOMAIN-SUFFIX value it came under
        var address: String   // "1.2.3.4" or "2600::1"
        var seen: Double      // seconds since 1970, last time DNS gave it
    }

    static let most = 128
    static let keepFor: Double = 14 * 86400
    /// Saved again only when an address is new or was last saved this long ago.
    static let refreshAfter: Double = 86400
    static let savedKey = "bt.directNames"

    private let rules: [String]
    private let never: Set<String>
    private let save: ([Known]) -> Void
    private(set) var known: [Known]

    /// `never`: addresses that must stay in the tunnel (its DNS servers) or
    /// are already outside it (the servers).
    init(rules: [String], never: Set<String>, saved: [Known], now: Double, save: @escaping ([Known]) -> Void) {
        self.rules = rules
        self.never = never
        self.save = save
        // a rule that was removed or switched off takes its addresses with it
        known = saved.filter { rules.contains($0.rule) && now - $0.seen < Self.keepFor && !never.contains($0.address) }
    }

    var addresses: [String] { known.map(\.address) }

    /// A packet the tunnel hands to the phone. Nearly all fail the first
    /// checks: a DNS answer is a small UDP packet from port 53.
    func look(at packet: Data, now: () -> Double = { Date().timeIntervalSince1970 }) {
        if rules.isEmpty || packet.count > 1280 || packet.count < 40 { return }
        packet.withUnsafeBytes { p in
            let udp: Int
            if p[0] >> 4 == 4 {
                // UDP, and not a later piece of a split packet
                guard p[9] == 17, p[6] & 0x1F == 0, p[7] == 0 else { return }
                udp = Int(p[0] & 15) * 4
            } else if p[0] >> 4 == 6 {
                guard p[6] == 17 else { return }
                udp = 40
            } else { return }
            guard udp >= 20, p.count >= udp + 8 + 12, p[udp] == 0, p[udp + 1] == 53 else { return }
            answer(UnsafeRawBufferPointer(rebasing: p[(udp + 8)...]), now: now())
        }
    }

    /// The rule `name` is under, if any.
    func rule(for name: String) -> String? {
        rules.first { name == $0 || name.hasSuffix("." + $0) }
    }

    private func answer(_ d: UnsafeRawBufferPointer, now: Double) {
        func u16(_ i: Int) -> Int { Int(d[i]) << 8 | Int(d[i + 1]) }
        // an answer, without an error, to one question
        guard d[2] & 0x80 != 0, d[3] & 0x0F == 0, u16(4) == 1 else { return }
        var at = 12
        var labels: [String] = []
        while true {
            guard at < d.count else { return }
            let n = Int(d[at])
            if n == 0 { at += 1; break }
            guard n < 64, at + 1 + n <= d.count else { return }
            labels.append(String(decoding: d[(at + 1)..<(at + 1 + n)], as: UTF8.self).lowercased())
            at += 1 + n
        }
        at += 4
        guard let rule = rule(for: labels.joined(separator: ".")) else { return }
        var changed = false
        for _ in 0..<min(u16(6), 32) {
            // the record's name: labels, a pointer, or labels then a pointer
            while true {
                guard at < d.count else { return finish(changed) }
                let n = Int(d[at])
                if n == 0 { at += 1; break }
                if n >= 0xC0 { at += 2; break }
                guard n < 64 else { return finish(changed) }
                at += 1 + n
            }
            guard at + 10 <= d.count else { break }
            let type = u16(at), length = u16(at + 8)
            at += 10
            guard at + length <= d.count else { break }
            if (type == 1 && length == 4) || (type == 28 && length == 16),
               let a = Self.text(Array(d[at..<(at + length)])), !never.contains(a) {
                changed = add(a, rule: rule, now: now) || changed
            }
            at += length
        }
        finish(changed)
    }

    private func finish(_ changed: Bool) { if changed { save(known) } }

    private func add(_ address: String, rule: String, now: Double) -> Bool {
        if let i = known.firstIndex(where: { $0.address == address && $0.rule == rule }) {
            guard now - known[i].seen >= Self.refreshAfter else { return false }
            known[i].seen = now
            return true
        }
        if known.count >= Self.most, let oldest = known.indices.min(by: { known[$0].seen < known[$1].seen }) {
            known.remove(at: oldest)
        }
        known.append(Known(rule: rule, address: address, seen: now))
        return true
    }

    /// The address as text; nil for one that isn't on the public internet,
    /// which a DNS answer must not be able to take out of the tunnel.
    static func text(_ b: [UInt8]) -> String? {
        if b.count == 4 {
            let bad = b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224
                || (b[0] == 100 && b[1] & 0xC0 == 64) || (b[0] == 169 && b[1] == 254)
                || (b[0] == 172 && b[1] & 0xF0 == 16) || (b[0] == 192 && b[1] == 168)
            return bad ? nil : b.map(String.init).joined(separator: ".")
        }
        guard b.count == 16, b[0] & 0xE0 == 0x20 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return b.withUnsafeBytes { inet_ntop(AF_INET6, $0.baseAddress, &buf, socklen_t(buf.count)) == nil }
            ? nil : String(cString: buf)
    }

    // MARK: Kept between connections, in the tunnel's own settings

    static func load() -> [Known] {
        UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode([Known].self, from: $0) } ?? []
    }

    static func store(_ known: [Known]) {
        if let d = try? JSONEncoder().encode(known) { UserDefaults.standard.set(d, forKey: savedKey) }
    }
}
