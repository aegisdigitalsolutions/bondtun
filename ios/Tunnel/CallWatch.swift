// Whether this phone rings or is on a call, for [Lines] pause-on-calls
// (CallPause.swift). CallKit's observer sees regular calls and app calls that
// use CallKit (FaceTime, WhatsApp...). Its callbacks run on their own queue;
// the tunnel's tick thread reads the answer through a lock.
import CallKit
import Foundation

final class CallWatch: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private let queue = DispatchQueue(label: "bondtun.calls")
    private let state = LockedValue(false)

    /// Any thread.
    var inCall: Bool { state.value }

    override init() {
        super.init()
        observer.setDelegate(self, queue: queue)
        queue.async { [weak self] in self?.refresh() }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        refresh()
    }

    private func refresh() {
        state.value = observer.calls.contains { !$0.hasEnded }
    }
}
