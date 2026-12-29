// Wi-Fi Aware test: can your devices link to each other directly, with no
// hotspot and no router, and does the link live in the tunnel (which keeps
// running with the phone locked) or only in the open app?
//
// Every device both publishes and looks for the service, links to every paired
// device it finds, and sends each one a small numbered datagram a second that
// the other sends back. It carries no tunnel traffic and changes no line.
//
// Network framework only: Apple says ordinary sockets can't use a Wi-Fi Aware
// link (developer.apple.com/forums/thread/838513).
#if os(iOS)
import Foundation
import Network
import WiFiAware

@available(iOS 26.0, *)
actor AwareLinkTest {
    static let shared = AwareLinkTest()
    /// Declared under WiFiAwareServices in both Info.plists.
    static let serviceName = "_bondtun-aware._udp"
    /// It stops by itself: the low-delay mode uses battery.
    static let maxMinutes = 30

    private typealias Stack = Coder<AwarePing, AwarePing, NetworkJSONCoder>

    private var report = AwareReport(place: "App")
    private var task: Task<Void, Never>?
    private var links: [WAPairedDevice.ID: Task<Void, Never>] = [:]
    private var peers: [WAPairedDevice.ID: AwarePeer] = [:]

    /// What an app message asks for; answers with the report either way.
    func handle(_ ask: AwareAsk, place: String) -> AwareReport {
        switch ask.action {
        case .start: start(place: place)
        case .stop: stop()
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

    private func start(place: String) {
        guard task == nil else { return }
        report = AwareReport(place: place)
        peers = [:]
        report.supported = WACapabilities.supportedFeatures.contains(.wifiAware)
        report.maxDevices = WACapabilities.maximumConnectableDevices
        guard let publish = WAPublishableService.allServices[Self.serviceName],
              let subscribe = WASubscribableService.allServices[Self.serviceName] else {
            report.note("iOS doesn't offer the service here: this part of the app has no Wi-Fi Aware permission")
            return
        }
        report.running = true
        report.note("Started")
        task = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.watchPaired() }
                group.addTask { await self.listen(publish) }
                group.addTask { await self.browse(subscribe) }
                group.addTask { try? await Task.sleep(for: .seconds(Self.maxMinutes * 60)) }
                // the first three only end when cancelled: this is the time limit, or Stop
                await group.next()
                group.cancelAll()
            }
            self.ended()
        }
    }

    private func stop() { task?.cancel() }

    private func ended() {
        for link in links.values { link.cancel() }
        links = [:]
        task = nil
        report.running = false
        report.note("Stopped")
    }

    private func note(_ text: String) { report.note(text) }

    // MARK: what runs until the test stops

    private func watchPaired() async {
        while !Task.isCancelled {
            do {
                for try await devices in WAPairedDevice.allDevices { setPaired(Array(devices.values)) }
            } catch {
                note("Paired list: \(error)")
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func setPaired(_ devices: [WAPairedDevice]) {
        report.paired = devices.map(Self.label).sorted()
    }

    private func listen(_ service: WAPublishableService) async {
        while !Task.isCancelled {
            do {
                try await NetworkListener(for: .wifiAware(.connecting(to: service, from: .allPairedDevices)),
                                          using: Self.parameters())
                    .onStateUpdate { _, state in
                        Task { await self.note("Being found: \(Self.words(state))") }
                    }
                    .run { connection in
                        // the other device's pings: send each one back
                        for try await (ping, _) in connection.messages where !ping.reply {
                            try await connection.send(AwarePing(n: ping.n, reply: true))
                        }
                    }
            } catch {
                if !Task.isCancelled { note("Being found failed: \(Self.words(error))") }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func browse(_ service: WASubscribableService) async {
        while !Task.isCancelled {
            do {
                let browser = NetworkBrowser(for: .wifiAware(.connecting(to: .allPairedDevices, from: service)))
                    .onStateUpdate { _, state in
                        Task { await self.note("Looking: \(Self.words(state))") }
                    }
                try await browser.run { (found: [WAEndpoint]) in
                    for endpoint in found { await self.link(to: endpoint) }
                }
            } catch {
                if !Task.isCancelled { note("Looking failed: \(Self.words(error))") }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    // MARK: one device

    private func link(to endpoint: WAEndpoint) {
        let id = endpoint.device.id
        guard task != nil, links[id] == nil else { return }
        let name = Self.label(endpoint.device)
        if peers[id] == nil { peers[id] = AwarePeer(name: name) }
        note("Found \(name)")
        links[id] = Task {
            do {
                try await self.ping(endpoint, id: id, name: name)
            } catch {
                if !Task.isCancelled { self.note("\(name): \(Self.words(error))") }
            }
            try? await Task.sleep(for: .seconds(3))
            self.unlinked(id, endpoint)
        }
    }

    /// The link ended: made again at once, whether or not the browser reports
    /// the device a second time.
    private func unlinked(_ id: WAPairedDevice.ID, _ endpoint: WAEndpoint) {
        links[id] = nil
        guard let task, !task.isCancelled else { return }
        peers[id]?.remade += 1
        link(to: endpoint)
    }

    private func ping(_ endpoint: WAEndpoint, id: WAPairedDevice.ID, name: String) async throws {
        let connection = NetworkConnection(to: endpoint, using: Self.parameters())
            .onStateUpdate { _, state in
                Task { await self.note("\(name): \(Self.words(state))") }
            }
        let sentAt = LockedValue<[Int: ContinuousClock.Instant]>([:])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await (ping, _) in connection.messages where ping.reply {
                    guard let at = sentAt.value[ping.n] else { continue }
                    let took = at.duration(to: .now) / .milliseconds(1)
                    await self.heard(id, rttMs: took)
                }
            }
            group.addTask {
                var n = 0
                while !Task.isCancelled {
                    n += 1
                    var open = sentAt.value.filter { $0.key > n - 30 }
                    open[n] = .now
                    sentAt.value = open
                    await self.sent(id)
                    try await connection.send(AwarePing(n: n, reply: false))
                    if n % 5 == 0, let path = try await connection.currentPath?.wifiAware {
                        await self.signal(id, path.performance.signalStrength)
                    }
                    try await Task.sleep(for: .seconds(1))
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func sent(_ id: WAPairedDevice.ID) { peers[id]?.sent += 1 }
    private func heard(_ id: WAPairedDevice.ID, rttMs: Double) { peers[id]?.heard(at: Date(), rttMs: rttMs) }
    private func signal(_ id: WAPairedDevice.ID, _ value: Double?) { peers[id]?.signal = value }

    /// Apple prints only the number ("-11993: Wi-Fi Aware"); its name says what happened.
    private static func words(_ what: Any) -> String {
        let text = "\(what)"
        guard let match = text.firstMatch(of: #/-119\d\d/#), let code = Int32(match.output),
              let error = NWError.wifiAware(code).wifiAware else { return text }
        let name: String
        switch error {
        case .serviceAlreadyPublishing, .serviceAlreadySubscribing:
            name = "something on this device already uses it: the other half of this test, or pairing. "
                + "Stop both; if it stays, restart the device"
        case .entitlementMissing: name = "no Wi-Fi Aware permission in this part of the app"
        case .noRadioResources: name = "the radio is busy"
        case .noPairedDevices: name = "no paired devices"
        case .publisherTimeout, .subscriberTimeout: name = "timed out"
        case .connectionFailed: name = "couldn't connect"
        case .connectionIdleTimeout: name = "closed for being idle"
        case .connectionTerminated: name = "the link was ended"
        default: name = String("\(error)".prefix { $0 != "(" })
        }
        return text + " (" + name + ")"
    }

    private static func label(_ d: WAPairedDevice) -> String {
        d.name ?? d.pairingInfo?.pairingName ?? "device \(d.id)"
    }

    /// Low delay on both ends: Apple says the two sides must ask for the same mode.
    private static func parameters() -> NWParametersBuilder<Stack> {
        .parameters {
            Coder(receiving: AwarePing.self, sending: AwarePing.self, using: NetworkJSONCoder()) { UDP() }
        }
        .wifiAware { $0.performanceMode = .realtime }
        .serviceClass(.interactiveVideo)
    }
}
#endif
