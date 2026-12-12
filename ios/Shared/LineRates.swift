// Live speed per line, from two readings of each line's byte counts a
// refresh apart (TunnelService polls once a second).
import Foundation

/// One line's byte counts at one reading.
struct LineCount: Equatable {
    let tx: UInt64
    let rx: UInt64
}

enum LineRates {
    /// What tells this line apart from the others in the readings: the
    /// engine's handle for it, never the name (two devices both named S26
    /// each lend a "S26 cell"). A tunnel that sends no handles: the name.
    static func key(_ l: LineSnapshot) -> String {
        if let h = l.handle { return "h\(h)" }
        return "n" + l.name
    }

    /// Each line's byte counts, by key.
    static func counts(_ lines: [LineSnapshot]) -> [String: LineCount] {
        var out: [String: LineCount] = [:]
        for l in lines { out[key(l)] = LineCount(tx: l.txBytes, rx: l.rxBytes) }
        return out
    }

    /// Mbit/s down and up for `line` since `before`, the counts `dt` seconds
    /// earlier. A line that wasn't in `before`, or a count that went down
    /// (the line was rebuilt): 0.
    static func rate(_ line: LineSnapshot, before: [String: LineCount], dt: Double) -> (down: Double, up: Double) {
        guard dt > 0, let b = before[key(line)] else { return (0, 0) }
        let down = Double(line.rxBytes &- min(b.rx, line.rxBytes)) * 8 / 1e6 / dt
        let up = Double(line.txBytes &- min(b.tx, line.txBytes)) * 8 / 1e6 / dt
        return (down, up)
    }
}
