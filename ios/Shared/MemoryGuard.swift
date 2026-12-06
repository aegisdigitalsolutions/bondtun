import Foundation

/// stub
struct MemoryGuard {
    let limitMB: Double
    private(set) var pauses = 0
    private(set) var peakMB = 0.0
    mutating func delay(nowMB: Double) -> TimeInterval { 0 }
}
