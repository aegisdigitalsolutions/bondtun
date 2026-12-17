import Foundation

/// Benches a borrowed line that has gone laggy (profile: [Lines]
/// borrowed-lag-limit-ms). A borrowed line is the other device's line, so when
/// that line goes bad (a half-set-up eSIM, a dead spot) every device that
/// borrows it waits on it: pages stall on the slowest piece. RelayManager asks
/// this once a second per borrowed line and drops the line while it is benched.
///
/// A line is laggy while its delay (the engine's smoothed round trip) is at
/// least the limit AND at least 3× the best other line's. It is benched only
/// once it has stayed laggy for 5 seconds, and only while some other line is
/// under the limit: a bad line beats no line, and when every line is slow
/// (a train, a crowded cell) nothing is benched. Its first 5 seconds after
/// being added don't count (the handshake's delay).
///
/// The bench lasts 30 seconds the first time. Benched again within 5 minutes
/// of coming back, it lasts twice as long as last time, up to 5 minutes, so a
/// line that stays bad is retried now and then, not every half minute.
struct LagBench {
    static let sustainMs: UInt64 = 5000
    static let warmupMs: UInt64 = 5000
    static let ratio = 3
    static let first: UInt64 = 30_000
    static let longest: UInt64 = 300_000

    let limitMs: Int
    private(set) var laggySince: UInt64?
    private(set) var until: UInt64 = 0
    private(set) var wait: UInt64 = 0

    init(limitMs: Int) { self.limitMs = limitMs }

    /// Is a line with delay `srttMs` laggy, next to `bestOtherMs` (the
    /// smallest delay among the other lines carrying traffic; nil: none)?
    ///
    /// `wifiMs` is this phone's own Wi-Fi line's delay (nil: no Wi-Fi line).
    /// A borrowed line is reached over that Wi-Fi, and on the lending phone's
    /// hotspot that Wi-Fi line rides the very same cellular. When it is over
    /// the limit too, the delay is the shared pipe filling up under our own
    /// load, not a broken line: nothing is benched. (Benching there threw the
    /// S26's line out every time it got busy, for up to 5 minutes, and pushed
    /// the traffic onto this phone's own data.)
    func isLaggy(srttMs: Int, bestOtherMs: Int?, wifiMs: Int? = nil) -> Bool {
        guard limitMs > 0, srttMs >= limitMs, let best = bestOtherMs, best > 0, best < limitMs else { return false }
        if let w = wifiMs, w >= limitMs { return false }
        return srttMs >= best * Self.ratio
    }

    /// Once a second for a borrowed line: true when it should be benched now.
    /// `age` is how long the line has been in (ms).
    mutating func check(now: UInt64, age: UInt64, srttMs: Int, bestOtherMs: Int?, wifiMs: Int? = nil) -> Bool {
        guard age >= Self.warmupMs, isLaggy(srttMs: srttMs, bestOtherMs: bestOtherMs, wifiMs: wifiMs) else {
            laggySince = nil
            return false
        }
        let since = laggySince ?? now
        laggySince = since
        return now - since >= Self.sustainMs
    }

    /// The line was benched at `now` (ms): how long it stays out.
    mutating func benched(at now: UInt64) -> UInt64 {
        wait = (wait > 0 && now < until + Self.longest) ? min(wait * 2, Self.longest) : Self.first
        until = now + wait
        laggySince = nil
        return wait
    }

    /// May the line be added back at `now` (ms)?
    func allows(_ now: UInt64) -> Bool { now >= until }
}
