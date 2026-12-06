// Bondtun test mode: settings tried live on the running tunnel, not saved.
// The app sends the tunnel the numbers to use now (the profile's, with the
// tried values over them); the tunnel applies them on its own thread from the
// next packet on, without reconnecting. Undo sends the profile's own, and a
// reconnect starts from the profile again.
import Foundation

struct TestModeMessage: Codable, Equatable {
    /// Every BBR2 / BBR number to set ("bbr2.loss-threshold": 10); the rest keep the protocol's.
    var cc: [String: Double] = [:]
    /// The upload limit and follow-% (engine-patches.sh section 6); 0 turns each off.
    var uploadLimitBps: UInt64 = 0
    var followPercent = 0
    var followWindowMs = 1000
    var followStartBps: UInt64 = 10_000_000
    var uploadBurstBytes = 64 * 1024

    init() {}

    init(_ t: EngineTuning) {
        cc = t.ccValues
        uploadLimitBps = t.uploadLimitBps ?? 0
        followPercent = t.followPercent ?? 0
        followWindowMs = t.followWindowMs
        followStartBps = t.followStartBps
        uploadBurstBytes = t.uploadBurstBytes
    }

    /// Under its own key, so it never passes for a snapshot request, nor one for it.
    private struct Wire: Codable { let bondtunTest: TestModeMessage }

    func encode() -> Data { (try? JSONEncoder().encode(Wire(bondtunTest: self))) ?? Data() }

    static func decode(_ data: Data) -> TestModeMessage? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(Wire.self, from: data))?.bondtunTest
    }
}
