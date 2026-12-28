// Bondtun: TunnelLog kept in the tunnel extension's own storage, so it
// survives iOS ending the tunnel. Any thread.
import Foundation
import Darwin

final class TunnelLogStore {
    private static let key = "bondtun.tunnel.log"
    private let lock = NSLock()
    private var log: TunnelLog

    init() {
        log = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(TunnelLog.self, from: $0) } ?? TunnelLog()
    }

    var events: [TunnelEvent] {
        lock.lock()
        defer { lock.unlock() }
        return log.events
    }

    func start(byYou: Bool) { change { $0.start(byYou: byYou, at: Self.now, boot: Self.bootTime()) } }
    func add(_ kind: TunnelEvent.Kind, _ detail: String = "") { change { $0.add(kind, detail, at: Self.now) } }
    func alive() { change { $0.alive(at: Self.now, memoryMB: MemoryBrake.footprintMB()) } }
    func end(_ kind: TunnelEvent.Kind, _ detail: String) { change { $0.end(kind, detail, at: Self.now) } }

    private func change(_ body: (inout TunnelLog) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&log)
        if let data = try? JSONEncoder().encode(log) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    private static var now: Double { Date().timeIntervalSince1970 }

    private static func bootTime() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Double(tv.tv_sec)
    }
}
