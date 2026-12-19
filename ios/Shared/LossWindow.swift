// Packet loss for the Home screen: the share of packets lost in the last
// few seconds, like the S26 app shows, from the engine's totals. The engine
// only counts up from the moment the tunnel started, so its total alone keeps
// one bad minute on screen for hours and looks like loss that builds up.
import Foundation

struct LossWindow {
    /// How far back the recent figure looks (s).
    static let seconds = 10.0

    private var samples: [(time: Double, sent: UInt64, lost: UInt64)] = []

    /// Takes a reading of the engine's totals at `time` (s). Totals that went
    /// down mean a new tunnel: the window starts over.
    mutating func add(time: Double, sent: UInt64, lost: UInt64) {
        if let last = samples.last, sent < last.sent || lost < last.lost || time < last.time {
            samples.removeAll()
        }
        samples.append((time, sent, lost))
        // Keep one reading at or before the window's start, so the span is full.
        while samples.count > 2, samples[1].time <= time - Self.seconds {
            samples.removeFirst()
        }
    }

    /// Percent of packets lost over the last `seconds`; nil until there are
    /// two readings, 0 when nothing was sent.
    var recentPct: Double? {
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return nil }
        let sent = last.sent - first.sent
        guard sent > 0 else { return 0 }
        return 100 * Double(min(last.lost - first.lost, sent)) / Double(sent)
    }

    /// Percent lost since the tunnel started (the engine's own totals).
    var totalPct: Double? {
        guard let last = samples.last, last.sent > 0 else { return nil }
        return 100 * Double(min(last.lost, last.sent)) / Double(last.sent)
    }

    mutating func reset() { samples.removeAll() }
}
