import Foundation

/// When Bluetooth internet may carry the tunnel (profile: [Lines] bluetooth =
/// backup). It is slow, and usually another phone's cellular that Wi-Fi reaches
/// faster, so it is never bonded next to a line that works. It joins only once
/// every other line is dead, and leaves again once one of them is back.
///
/// Dead: there is no other line for 2 s, or this phone has been sending on
/// them for 5 s and not one byte came back on any. A quiet line is not a dead
/// one (nothing was sent, so nothing is owed), and neither is a slow one.
///
/// PathBinder asks once a second. The same rules as the S26's
/// tools/android/StandbyLine.kt.
struct StandbyLine {
    /// Another line of this phone, as the engine lists it.
    struct Line: Equatable {
        var id: Int64
        var tx: UInt64
        var rx: UInt64
        /// The engine gave up on it.
        var closed: Bool = false
    }

    static let noLineMs: UInt64 = 2000
    static let silentMs: UInt64 = 5000
    /// How long the others must be back before the standby leaves: the only time
    /// both carry traffic, so it is short.
    static let backMs: UInt64 = 5000
    /// Needed again within a minute of leaving, it stays twice as long.
    static let longestBackMs: UInt64 = 20_000
    static let againMs: UInt64 = 60_000
    /// A gap this long between two looks: the phone slept. Its silence then
    /// says nothing about the lines.
    static let sleptMs: UInt64 = 4000
    static let renewMs: UInt64 = 30_000

    /// The standby line should be up.
    private(set) var on = false

    private var seen: [Int64: Line] = [:]
    private var lookedAt: UInt64?
    private var emptySince: UInt64?
    private var unansweredSince: UInt64?
    private var backSince: UInt64?
    private var stay = StandbyLine.backMs
    private var leftAt: UInt64?
    private var renewedAt: UInt64?

    /// One look at the other lines at `now` (monotonic ms). Returns the lines
    /// to open again: the engine stops trying a dead line after a few minutes,
    /// and with the standby keeping the tunnel up it would never come back.
    mutating func look(now: UInt64, lines all: [Line]) -> [Int64] {
        let lines = all.filter { !$0.closed }
        var sent = false, heard = false
        for l in lines {
            let before = seen[l.id]
            if l.tx > before?.tx ?? 0 { sent = true }
            if l.rx > before?.rx ?? 0 { heard = true }
        }
        seen = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if let last = lookedAt, now - last >= Self.sleptMs {
            emptySince = nil
            unansweredSince = nil
            backSince = nil
        }
        lookedAt = now

        emptySince = lines.isEmpty ? (emptySince ?? now) : nil
        if heard {
            unansweredSince = nil
        } else if sent, unansweredSince == nil {
            unansweredSince = now
        }
        let dead = emptySince.map { now - $0 >= Self.noLineMs } ?? false
            || unansweredSince.map { now - $0 >= Self.silentMs } ?? false

        if !on {
            guard dead else { return [] }
            on = true
            backSince = nil
            renewedAt = now
            let again = leftAt.map { now - $0 < Self.againMs } ?? false
            stay = again ? min(stay * 2, Self.longestBackMs) : Self.backMs
            return []
        }
        if dead || lines.isEmpty {
            backSince = nil
        } else if heard, backSince == nil {
            backSince = now
        }
        if let back = backSince, now - back >= stay {
            on = false
            leftAt = now
            return []
        }
        let closed = all.filter(\.closed).map(\.id)
        guard !closed.isEmpty, now - (renewedAt ?? 0) >= Self.renewMs else { return [] }
        renewedAt = now
        return closed
    }

    /// Which interface to use as the standby: internet that is neither the
    /// phone's Wi-Fi (en0) nor its cellular, nor a tunnel, nor a link that
    /// only reaches devices nearby. iOS gives Bluetooth internet no type of
    /// its own, so it is known by what it is not.
    static func usable(_ interface: String) -> Bool {
        let not = ["en0", "pdp_ip", "lo", "utun", "ipsec", "ppp", "awdl", "llw", "nan", "ap", "bridge", "anpi"]
        return !not.contains { $0 == "en0" ? interface == $0 : interface.hasPrefix($0) }
    }
}
