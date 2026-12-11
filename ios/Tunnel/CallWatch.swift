// Whether this phone rings or is on a call, for [Lines] pause-on-calls
// (CallPause.swift). CallKit's observer sees regular calls and app calls that
// use CallKit (FaceTime, WhatsApp...). Its callbacks run on their own queue;
// the tunnel's tick thread reads the answer through a lock.
import CallKit
import Foundation

final class CallWatch: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private let queue = DispatchQueue(label: "bondtun.calls")
    private let lock = NSLock()
    private var calling = false

    /// Any thread.
    var inCall: Bool {
        lock.lock()
        defer { lock.unlock() }
        return calling
    }

    override init() {
        super.init()
        observer.setDelegate(self, queue: queue)
        queue.async { [weak self] in self?.refresh() }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        refresh()
    }

    private func refresh() {
        let now = observer.calls.contains { !$0.hasEnded }
        lock.lock()
        calling = now
        lock.unlock()
    }
}
