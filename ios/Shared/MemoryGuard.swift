// Bondtun: the tunnel's memory guard (profile memory-guard). iOS ends a
// packet tunnel that passes 50 MB. When the tunnel's memory is at the guard
// and still climbing, the next read of the phone's packets waits a moment:
// what the tunnel already holds keeps going out (and is freed as the server
// confirms it), while apps wait for room. Memory that sits still at the
// guard (freed and reused) never stops reading.
import Foundation

struct MemoryGuard {
    /// The guard in MB; 0 = off.
    let limitMB: Double
    /// How long one pause lets what is held drain before the next look.
    static let pauseSeconds: TimeInterval = 0.02
    /// A rise smaller than this is memory sitting still, not climbing.
    static let climbMB = 0.25

    /// Pauses so far, and the most memory seen.
    private(set) var pauses = 0
    private(set) var peakMB = 0.0
    /// The level a climb is measured from: the last pause, or lower when
    /// memory has come down since.
    private var markMB = 0.0

    init(limitMB: Double) { self.limitMB = limitMB }

    /// Seconds to wait before the next read at this much memory; 0 = read now.
    mutating func delay(nowMB: Double) -> TimeInterval {
        peakMB = max(peakMB, nowMB)
        guard limitMB > 0, nowMB >= limitMB else {
            markMB = nowMB
            return 0
        }
        guard nowMB > markMB + Self.climbMB else {
            markMB = min(markMB, nowMB)
            return 0
        }
        markMB = nowMB
        pauses += 1
        return Self.pauseSeconds
    }
}
