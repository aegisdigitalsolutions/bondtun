import Foundation

/// What PathBinder does with a line (one per interface type) after a fresh
/// look at which interfaces iOS shows up for that type.
enum LineStep: Equatable {
    case keep
    case add
    case remove
    /// The type is up on another interface than the one the line's socket is
    /// tied to: with two eSIMs, iOS moved data from one SIM's interface to
    /// the other's (pdp_ip0 → pdp_ip1). Rebind on the new one now; the old
    /// socket would otherwise hold the line until its sends fail.
    case move
}

enum LineBinding {
    /// `bound`: the interface the line's socket is tied to (nil: none).
    /// `available`: the interfaces of that type iOS shows up now, in its order.
    /// A line stays on its interface while that one is still listed, even if
    /// another is listed first, so it never flaps between two.
    static func step(bound: String?, available: [String]) -> LineStep {
        guard let bound else { return available.isEmpty ? .keep : .add }
        if available.isEmpty { return .remove }
        return available.contains(bound) ? .keep : .move
    }
}
