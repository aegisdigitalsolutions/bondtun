// Bondtun's lines over Wi-Fi Aware (Lines → Links → Wi-Fi Aware): each link to
// another device (AwareLinker) becomes one more link for RelayManager, through
// a bridge to ordinary sockets (AwareBridge). Off unless switched on.
//
// Not known yet: whether iOS keeps such a link up in the tunnel with the phone
// locked. Apple doesn't say; the Wi-Fi Aware test measures it.
import Foundation

@available(iOS 26.0, *)
final class AwareLines: Sendable {
    /// Links that are up, by name: a new name each time one is made.
    private let up: @Sendable (String, AwareBridge) -> Void
    private let down: @Sendable (String) -> Void
    private let count = LockedValue(0)
    private let state: LockedValue<AwareReport>
    private let task = LockedValue<Task<Void, Never>?>(nil)

    var report: AwareReport { state.value }

    init(role: AwareRole, up: @escaping @Sendable (String, AwareBridge) -> Void, down: @escaping @Sendable (String) -> Void) {
        self.up = up
        self.down = down
        state = LockedValue(AwareReport(place: "Lines", role: role, mode: .alongside, running: true))
        let state = state
        let linker = AwareLinker(
            role: role, mode: .alongside,   // the phones are on a Wi-Fi or the S26's hotspot too
            note: { text in
                log.notice("[aware] \(text, privacy: .public)")
                state.update { $0.note(text) }
            },
            paired: { names in state.update { $0.paired = names } },
            carry: { [weak self] link in try await self?.carry(link) })
        task.value = Task { await linker.run() }
    }

    func stop() {
        task.value?.cancel()
        state.update { $0.running = false }
    }

    private func carry(_ link: AwareLink) async throws {
        guard let bridge = AwareBridge() else {
            state.update { $0.note("\(link.name): no local socket, errno \(errno)") }
            return
        }
        defer { bridge.close() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var tooBig = false
                for await frame in bridge.outgoing {
                    let most = link.maxDatagram
                    if most > 0 && frame.count > most {
                        if !tooBig { self.state.update { $0.note("\(link.name): \(frame.count) bytes don't fit, the most is \(most)") } }
                        tooBig = true
                        continue
                    }
                    try await link.send(frame)
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    bridge.keepAlive()
                    try await Task.sleep(for: .seconds(2))
                }
            }
            group.addTask {
                // the lines get the link once the other device was heard on it
                bridge.received(try await link.receive())
                self.count.update { $0 += 1 }
                let name = "aware\(self.count.value)"
                self.state.update { $0.note("\(link.name): LINKED") }
                self.up(name, bridge)
                defer { self.down(name) }
                while true { bridge.received(try await link.receive()) }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
