import Foundation

/// When a line dropped because the phone kept refusing its sends may be added
/// back (PathBinder). The first time it waits a second. Dropped for this again
/// within a minute of coming back, it waits twice as long as last time, up to
/// a minute, so a line iOS shows as up but won't send on is retried, not
/// rebuilt every second.
struct RefusedHold {
    private(set) var until: UInt64 = 0
    private(set) var wait: UInt64 = 0

    static let first: UInt64 = 1000
    static let longest: UInt64 = 60_000

    /// The line was dropped at `now` (ms): how long it waits.
    mutating func dropped(at now: UInt64) -> UInt64 {
        wait = (wait > 0 && now < until + Self.longest) ? min(wait * 2, Self.longest) : Self.first
        until = now + wait
        return wait
    }

    /// May the line be added back at `now` (ms)?
    func allows(_ now: UInt64) -> Bool { now >= until }
}
