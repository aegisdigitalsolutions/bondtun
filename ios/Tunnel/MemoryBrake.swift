// Bondtun: the tunnel's own memory, for the memory guard (profile
// memory-guard, MemoryGuard) and the Home screen. Tick-thread-confined, like
// the engine: the read loop's rearm and SnapshotCache both run there.
import Foundation
import os
import Darwin

final class MemoryBrake {
    private var rule: MemoryGuard
    /// Uptime (s) of the last give-back to iOS: at most four a second.
    private var lastRelief: TimeInterval = 0
    private var holding = false
    /// The latest reading and the most seen (MB), as iOS counts them.
    private(set) var nowMB = 0.0
    private(set) var peakMB = 0.0
    /// Freed memory handed back to iOS so far (MB).
    private(set) var releasedMB = 0.0

    /// The limit iOS gives this tunnel (MB), measured at start; nil = unknown.
    let iosLimitMB: Double?

    init(guardMB: Int, iosLimitMB: Double? = nil) {
        rule = MemoryGuard(limitMB: Double(guardMB))
        self.iosLimitMB = iosLimitMB
    }

    var guardMB: Double { rule.limitMB }
    var pauses: Int { rule.pauses }

    /// Seconds the next packet read waits; 0 = read now.
    func nextWait() -> TimeInterval {
        guard var mb = refresh() else { return 0 }
        if rule.limitMB > 0, mb >= rule.limitMB {
            let t = ProcessInfo.processInfo.systemUptime
            if t - lastRelief >= 0.25 {
                lastRelief = t
                // malloc keeps freed memory for reuse, and iOS still counts
                // it: hand it back so only memory in use meets the guard.
                let freed = malloc_zone_pressure_relief(nil, 0)
                if freed > 0, let after = refresh() {
                    releasedMB += Double(freed) / 1_048_576
                    mb = after
                }
            }
        }
        let wait = rule.delay(nowMB: mb)
        if wait > 0, !holding {
            holding = true
            log.notice("[bondtun] memory guard: \(mb, format: .fixed(precision: 1), privacy: .public) MB and climbing, reads wait")
        } else if holding, mb < rule.limitMB {
            holding = false
            log.notice("[bondtun] memory guard: back under (peak \(self.peakMB, format: .fixed(precision: 1), privacy: .public) MB, \(self.rule.pauses, privacy: .public) waits, \(self.releasedMB, format: .fixed(precision: 1), privacy: .public) MB given back)")
        }
        return wait
    }

    /// Takes a fresh reading.
    @discardableResult
    func refresh() -> Double? {
        guard let mb = Self.footprintMB() else { return nil }
        nowMB = mb
        peakMB = max(peakMB, mb)
        return mb
    }

    /// The most memory iOS lets this tunnel use (MB): what it uses now plus
    /// what is left before iOS ends it. Taken once at start. nil where iOS
    /// sets no limit (os_proc_available_memory answers 0).
    static func limitMB() -> Double? {
        let left = os_proc_available_memory()
        guard left > 0, let used = footprintMB() else { return nil }
        return used + Double(left) / 1_048_576
    }

    /// The tunnel's memory as iOS counts it against its limit (phys_footprint).
    static func footprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : nil
    }
}
