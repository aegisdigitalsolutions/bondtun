// A value one thread writes and any thread reads, behind one lock. For
// hand-offs like the line list the tunnel's tick thread keeps and the
// super-network hello reads (TunnelNetwork.swift): reading through an
// asynchronous hop to the tick thread returned before the hop ran.
import Foundation

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    /// Reads and writes in one step.
    func update(_ change: (inout T) -> Void) {
        lock.lock()
        change(&stored)
        lock.unlock()
    }
}
