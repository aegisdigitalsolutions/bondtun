// Bondtun test mode: settings tried live on the running tunnel, not saved.
import Foundation

/// stub
struct TestModeMessage: Codable, Equatable {
    var cc: [String: Double] = [:]
    var uploadLimitBps: UInt64 = 0
    var followPercent = 0
    var followWindowMs = 1000
    var followStartBps: UInt64 = 10_000_000
    var uploadBurstBytes = 64 * 1024

    init() {}
    init(_ t: EngineTuning) {}
    func encode() -> Data { Data() }
    static func decode(_ data: Data) -> TestModeMessage? { nil }
}
