// Wi-Fi Aware test: can your devices link to each other directly, with no
// hotspot and no router, and does the link live in the tunnel (which keeps
// running with the phone locked) or only in the open app?
//
// One device answers and the others connect to it (AwareLinker). On every
// link both ends send a small numbered datagram a second, which the other
// sends back. It carries no tunnel traffic and changes no line.
#if os(iOS)
import Foundation
import WiFiAware

@available(iOS 26.0, *)
actor AwareLinkTest {
    static let shared = AwareLinkTest()
    /// It stops by itself: it uses battery.
    static let maxMinutes = 30

    private var report = AwareReport(place: "App")
    private var task: Task<Void, Never>?
    private var peers: [String: AwarePeer] = [:]

    /// What an app message asks for; answers with the report either way.
    func handle(_ ask: AwareAsk, place: String) -> AwareReport {
        switch ask.action {
        case .start: start(place: place, role: ask.role ?? .answer, mode: ask.mode ?? .alongside)
        case .stop: task?.cancel()
        case .read: report.place = place
        }
        return current()
    }

    private func current() -> AwareReport {
        var r = report
        r.peers = peers.values.sorted { $0.name < $1.name }
        r.networks = SuperNetwork.localNetworks().map { ($0.iface ?? "?") + " " + $0.ip }
        return r
    }

    private func start(place: String, role: AwareRole, mode: AwareMode) {
        guard task == nil else { return }
        report = AwareReport(place: place, role: role, mode: mode)
        peers = [:]
        report.supported = WACapabilities.supportedFeatures.contains(.wifiAware)
        report.maxDevices = WACapabilities.maximumConnectableDevices
        report.running = true
        report.note("Started")
        let linker = AwareLinker(role: role, mode: mode, note: { text in Task { await self.note(text) } },
                                 paired: { names in Task { await self.setPaired(names) } },
                                 carry: { try await self.ping($0) })
        task = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await linker.run() }
                group.addTask { try? await Task.sleep(for: .seconds(Self.maxMinutes * 60)) }
                // the first only ends when cancelled: this is the time limit, or Stop
                await group.next()
                group.cancelAll()
            }
            self.ended()
        }
    }

    private func ended() {
        task = nil
        report.running = false
        report.note("Stopped")
    }

    private func note(_ text: String) { report.note(text) }
    private func setPaired(_ names: [String]) { report.paired = names }

    // MARK: one link

    private func ping(_ link: AwareLink) async throws {
        let id = link.deviceID.map(String.init) ?? link.name
        if peers[id] == nil { peers[id] = AwarePeer(name: link.name) } else { peers[id]?.remade += 1 }
        let sentAt = LockedValue<[Int: ContinuousClock.Instant]>([:])
        // answers go out with the pings: one sender per link
        let (answers, answer) = AsyncStream.makeStream(of: AwarePing.self, bufferingPolicy: .bufferingNewest(20))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    guard let ping = AwarePing.decode(try await link.receive()) else { continue }
                    if !ping.reply {
                        answer.yield(AwarePing(n: ping.n, reply: true))
                    } else if let at = sentAt.value[ping.n] {
                        await self.heard(id, rttMs: at.duration(to: .now) / .milliseconds(1))
                    }
                }
            }
            group.addTask {
                for await ping in answers { try await link.send(ping.encode()) }
            }
            group.addTask {
                var n = 0
                while !Task.isCancelled {
                    n += 1
                    let number = n
                    sentAt.update { open in
                        open[number] = .now
                        open[number - 30] = nil
                    }
                    await self.sent(id)
                    answer.yield(AwarePing(n: number, reply: false))
                    if n % 5 == 0 { await self.signal(id, await link.signal()) }
                    try await Task.sleep(for: .seconds(1))
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func sent(_ id: String) { peers[id]?.sent += 1 }
    private func heard(_ id: String, rttMs: Double) { peers[id]?.heard(at: Date(), rttMs: rttMs) }
    private func signal(_ id: String, _ value: Double?) { peers[id]?.signal = value }
}
#endif
