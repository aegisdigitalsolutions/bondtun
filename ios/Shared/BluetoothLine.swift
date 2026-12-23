import Foundation

/// Bluetooth internet (profile: [Lines] bluetooth). It joins as an extra line
/// whenever it is there, and the engine decides what it carries
/// (tools/engine-patches.sh 15): uploads next to a line that works, everything
/// while none does.
///
/// With it up the tunnel never goes down as a whole, and only that would give
/// a line the engine closed (after minutes without an answer) a new start. So
/// PathBinder opens such a line again. The same rule as the S26's
/// tools/android/LineRenewal.kt.
struct BluetoothLine {
    static let renewMs: UInt64 = 30_000

    private var closedSince: [Int64: UInt64] = [:]

    /// One look at the lines the engine has closed though their network is
    /// still there, at `now` (monotonic ms). Returns those to open again.
    mutating func renew(now: UInt64, closed: [Int64]) -> [Int64] {
        closedSince = Dictionary(closed.map { ($0, closedSince[$0] ?? now) }, uniquingKeysWith: { a, _ in a })
        let due = closed.filter { now - closedSince[$0]! >= Self.renewMs }
        for id in due { closedSince[id] = now }
        return due
    }

    /// Which interface to use: internet that is neither the phone's Wi-Fi
    /// (en0) nor its cellular, nor a tunnel, nor a link that only reaches
    /// devices nearby. iOS gives Bluetooth internet no type of its own, so it
    /// is known by what it is not.
    static func usable(_ interface: String) -> Bool {
        let not = ["pdp_ip", "lo", "utun", "ipsec", "ppp", "awdl", "llw", "nan", "ap", "bridge", "anpi"]
        return interface != "en0" && !not.contains { interface.hasPrefix($0) }
    }
}
