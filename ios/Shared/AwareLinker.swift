// Keeps this device linked to your other ones over Wi-Fi Aware, straight from
// device to device. Used by the Wi-Fi Aware test and by the lines that run
// over such links (AwareLines).
//
// One device answers, the others connect to it (AwareRole). Both roles on one
// device did link two iPhones on Dec 29, but another developer reported to
// Apple that it never does (developer.apple.com/forums/thread/811828),
// and one role each needs only one link per pair of devices.
//
// The mode (AwareMode) matters more: in the low-delay one, two iPhones joined
// to a Wi-Fi found each other and both failed with -11987 at once.
//
// Network framework only: Apple says ordinary sockets can't use a Wi-Fi Aware
// link (developer.apple.com/forums/thread/838513).
#if os(iOS)
import Foundation
import Network
import WiFiAware

/// One link that is up or being made: datagrams in, datagrams out.
@available(iOS 26.0, *)
final class AwareLink: Sendable {
    let name: String
    let deviceID: UInt64?
    private let connection: NetworkConnection<UDP>
    private let watch: LockedValue<AwareWatch>

    fileprivate init(name: String, deviceID: UInt64?, connection: NetworkConnection<UDP>, watch: LockedValue<AwareWatch>) {
        self.name = name
        self.deviceID = deviceID
        self.connection = connection
        self.watch = watch
    }

    func send(_ data: Data) async throws { try await connection.send(data) }

    func receive() async throws -> Data {
        let (data, _) = try await connection.receive()
        watch.update { $0.heard(at: AwareWatch.now()) }
        return data
    }

    /// iOS's own signal reading, 0...1.
    func signal() async -> Double? { (try? await connection.currentPath?.wifiAware)?.performance.signalStrength }
    /// Largest datagram it takes; 0: not known yet.
    var maxDatagram: Int { connection.maximumDatagramSize }
}

@available(iOS 26.0, *)
actor AwareLinker {
    /// Declared under WiFiAwareServices in both Info.plists. iOS lets one user
    /// per device publish it: the test, pairing and the lines take turns.
    static let serviceName = "_bondtun-aware._udp"

    private let role: AwareRole
    private let mode: AwareMode
    private let note: @Sendable (String) -> Void
    private let paired: @Sendable ([String]) -> Void
    /// Carries the traffic of one link; the link ends when it returns or throws.
    private let carry: @Sendable (AwareLink) async throws -> Void

    private var links: [WAPairedDevice.ID: Task<Void, Never>] = [:]
    private var search: Task<Void, any Error>?
    private var retry = AwareRetry()

    init(role: AwareRole, mode: AwareMode, note: @escaping @Sendable (String) -> Void, paired: @escaping @Sendable ([String]) -> Void,
         carry: @escaping @Sendable (AwareLink) async throws -> Void) {
        self.role = role
        self.mode = mode
        self.note = note
        self.paired = paired
        self.carry = carry
    }

    /// Until cancelled.
    func run() async {
        guard let publish = WAPublishableService.allServices[Self.serviceName],
              let subscribe = WASubscribableService.allServices[Self.serviceName] else {
            note("iOS doesn't offer the service here: this part of the app has no Wi-Fi Aware permission")
            return
        }
        var known: Set<WAPairedDevice.ID>?
        var serving: Task<Void, Never>?
        while !Task.isCancelled {
            do {
                for try await devices in WAPairedDevice.allDevices {
                    let list = Array(devices.values)
                    paired(list.map(Self.label).sorted())
                    let ids = Set(list.map(\.id))
                    guard ids != known else { continue }
                    let first = known == nil
                    known = ids
                    // One opened before a device was paired doesn't take that
                    // device: start again, a moment after the pairing.
                    serving?.cancel()
                    await serving?.value
                    serving = nil
                    if ids.isEmpty {
                        note("No paired device yet: pair one in the Wi-Fi Aware test")
                        continue
                    }
                    if !first {
                        note("The paired devices changed: starting again")
                        try? await Task.sleep(for: .seconds(1))
                    }
                    if Task.isCancelled { break }
                    serving = Task { await self.serve(publish, subscribe) }
                }
            } catch {
                if !Task.isCancelled { note("Paired list: \(error)") }
            }
            try? await Task.sleep(for: .seconds(5))
        }
        serving?.cancel()
        await serving?.value
    }

    private func serve(_ publish: WAPublishableService, _ subscribe: WASubscribableService) async {
        while !Task.isCancelled {
            switch role {
            case .answer: await answer(publish)
            case .connect: await look(subscribe)
            }
            // whatever ended it (a timeout, the radio): again, with a fresh one
            try? await Task.sleep(for: .seconds(retry.waitSec))
        }
        for link in links.values { link.cancel() }
        for link in links.values { await link.value }
        links = [:]
    }

    // MARK: the device that answers

    private func answer(_ service: WAPublishableService) async {
        do {
            try await NetworkListener(for: .wifiAware(.connecting(to: service, from: .allPairedDevices,
                                                                  datapath: mode == .lowDelay ? .realtime : .defaults)),
                                      using: Self.parameters(mode))
                .onStateUpdate { [note] _, state in note("Answering: \(Self.words(state))") }
                .run { connection in
                    let device = await Self.device(of: connection)
                    let name = device.map(Self.label) ?? "a device"
                    self.note("\(name): it connected")
                    await self.hold(connection, name: name, deviceID: device?.id, LockedValue(AwareWatch(started: AwareWatch.now())))
                }
        } catch {
            if !Task.isCancelled { note("Answering stopped: \(Self.words(error))") }
        }
    }

    /// Who connected: known once the link's path is.
    private static func device(of connection: NetworkConnection<UDP>) async -> WAPairedDevice? {
        for _ in 0..<10 {
            if let path = try? await connection.currentPath?.wifiAware { return path.endpoint.device }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: the devices that connect

    private func look(_ service: WASubscribableService) async {
        let task = Task<Void, any Error> {
            let browser = NetworkBrowser(for: .wifiAware(.connecting(to: .allPairedDevices, from: service)))
                .onStateUpdate { [note] _, state in note("Looking: \(Self.words(state))") }
            try await browser.run { (found: [WAEndpoint]) in
                for endpoint in found { await self.link(to: endpoint) }
            }
        }
        search = task
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            if !task.isCancelled { note("Looking stopped: \(Self.words(error))") }
        }
    }

    private func link(to endpoint: WAEndpoint) {
        let id = endpoint.device.id
        guard links[id] == nil, search?.isCancelled == false else { return }
        let name = Self.label(endpoint.device)
        note("Found \(name)")
        links[id] = Task {
            let watch = LockedValue(AwareWatch(started: AwareWatch.now()))
            let lastPath = LockedValue("")
            let connection = NetworkConnection(to: endpoint, using: Self.parameters(mode))
                .onStateUpdate { [note] _, state in
                    note("\(name): \(Self.words(state))")
                    if case .waiting = state {
                        watch.update { $0.trouble(at: AwareWatch.now()) }
                    } else {
                        watch.update { $0.troubleOver() }
                    }
                }
                .onPathUpdate { [note] _, path in
                    let text = Self.onPath(path)
                    guard text != lastPath.value else { return }
                    lastPath.value = text
                    note("\(name): \(text)")
                }
            await self.hold(connection, name: name, deviceID: id, watch)
            self.unlinked(id, worked: watch.value.lastHeard != nil)
        }
    }

    /// A browser doesn't report a device it already reported: look again with
    /// a new one, which also gives a fresh endpoint. Links that are up stay.
    private func unlinked(_ id: WAPairedDevice.ID, worked: Bool) {
        links[id] = nil
        if worked { retry.worked() } else { retry.failed() }
        search?.cancel()
    }

    // MARK: one link

    private func hold(_ connection: NetworkConnection<UDP>, name: String, deviceID: UInt64?,
                      _ watch: LockedValue<AwareWatch>) async {
        let link = AwareLink(name: name, deviceID: deviceID, connection: connection, watch: watch)
        let why = await withTaskGroup(of: String?.self) { group in
            group.addTask { [carry] in
                do {
                    try await carry(link)
                    return nil
                } catch {
                    return Task.isCancelled ? nil : Self.words(error)
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    if let why = watch.value.ended(at: AwareWatch.now()) { return why }
                    try? await Task.sleep(for: .seconds(1))
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if !Task.isCancelled { note("\(name): link over" + (why.map { ", " + $0 } ?? "")) }
    }

    // MARK: words and settings

    /// Apple prints only the number ("-11993: Wi-Fi Aware"); its name says what happened.
    static func words(_ what: Any) -> String {
        let text = "\(what)"
        guard let match = text.firstMatch(of: #/-119\d\d/#), let code = Int32(match.output),
              let error = NWError.wifiAware(code).wifiAware else { return text }
        let name: String
        switch error {
        case .serviceAlreadyPublishing, .serviceAlreadySubscribing:
            name = "something on this device already uses it: the test, pairing, or the lines over Wi-Fi Aware. "
                + "Stop the others; if it stays, restart the device"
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

    /// What the link runs on: with no address of its own it can't come up.
    private static func onPath(_ path: NWPath) -> String {
        var s = "path \(path.status) on " + path.availableInterfaces.map(\.name).joined(separator: "+")
        if path.status != .satisfied { s += ", \(path.unsatisfiedReason)" }
        return s + (path.localEndpoint == nil ? ", no address yet" : ", has an address")
    }

    static func label(_ d: WAPairedDevice) -> String {
        d.name ?? d.pairingInfo?.pairingName ?? "device \(d.id)"
    }

    private static func parameters(_ mode: AwareMode) -> NWParametersBuilder<UDP> {
        .parameters { UDP() }
            .wifiAware { $0.performanceMode = mode == .lowDelay ? .realtime : .bulk }
            .serviceClass(mode == .lowDelay ? .interactiveVideo : .bestEffort)
    }
}
#endif
