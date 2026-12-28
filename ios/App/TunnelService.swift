// Talks to iOS's VPN settings and to the running tunnel: saves the current
// configuration, starts/stops/reconnects, and polls live numbers once a second.
import Foundation
import NetworkExtension
import UIKit
import WidgetKit

struct LineRate: Identifiable, Equatable {
    /// LineRates.key: the line's own handle, so two lines with the same
    /// name are still two rows.
    var id: String { key }
    let key: String
    let name: String
    let kind: String
    let status: Int32
    let srttMs: Int32
    let downMbps: Double
    let upMbps: Double
    let downMB: Double
    let upMB: Double
    var isBluetooth: Bool { name == "Bluetooth" }
    /// Bluetooth is a line in use too; its status only says that it is the extra one.
    var inUse: Bool { status == 1 || (status == 3 && isBluetooth) }
}

@MainActor
final class TunnelService: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var snapshot: TunnelSnapshot?
    @Published private(set) var lines: [LineRate] = []
    @Published private(set) var totalDownMbps = 0.0
    @Published private(set) var totalUpMbps = 0.0
    /// Packets lost in the last 10 s, and since the tunnel started (percent).
    @Published private(set) var recentLossPct: Double?
    @Published private(set) var totalLossPct: Double?
    @Published private(set) var lastError: String?
    @Published private(set) var busy = false
    /// The configuration the running tunnel was started with.
    @Published private(set) var appliedConfig: AppConfig?
    /// A settings change is being applied (the tunnel reconnects for a second).
    @Published private(set) var applying = false
    /// Test mode: settings tried live on the running tunnel, not saved (key id: value).
    @Published private(set) var testValues: [String: String] = [:]
    /// The super network: every device signed in to your server, read from the
    /// tunnel extension's snapshot (the extension runs the hello, so the list
    /// keeps updating while the app is backgrounded), and this device's own id.
    @Published private(set) var network: [NetDevice] = []
    @Published private(set) var networkSelfID: String?
    /// Kept for the Lines view's status line; the extension owns the hello now.
    @Published private(set) var networkNote: String?
    /// Drops and reconnects, from the tunnel's own log (oldest first).
    @Published private(set) var events: [TunnelEvent] = []

    /// The links to other devices chosen by hand (LinksView).
    @Published private(set) var linkPicks = LinkPicks.saved()

    private var applyTask: Task<Void, Never>?
    private static let appliedKey = "bondtun.applied.v5"
    /// The main and backup line the running tunnel was started with.
    private static let appliedOrderKey = "bondtun.applied.lineOrder"
    private var order: [String] { [linkPicks.main ?? "", linkPicks.backup ?? ""] }

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var poller: Task<Void, Never>?
    private var previous: (time: Double, counts: [String: LineCount])?
    private var loss = LossWindow()
    /// What the devices using this one's cellular send and get now, Mbit/s; nil: not sharing.
    @Published private(set) var lent: (down: Double, up: Double)?
    /// The same for each of them, by name: a device that pulls from this one.
    @Published private(set) var borrowers: [String: (down: Double, up: Double)] = [:]
    private var previousBorrowed: (time: Double, by: [String: BorrowerSnapshot])?
    private var previousLent: (time: Double, down: UInt64, up: UInt64)?

    var isRunning: Bool { status == .connected || status == .connecting || status == .reasserting }
    var isConnected: Bool { status == .connected }

    var stateText: String {
        switch status {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .reasserting: return "Reconnecting…"
        case .disconnecting: return "Disconnecting…"
        case .disconnected: return "Not connected"
        case .invalid: return "Not set up yet"
        @unknown default: return "Unknown"
        }
    }

    func load() async {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = all.first
            watch()
            setStatus(manager?.connection.status ?? .invalid)
            // Reopened while connected: remember what the running tunnel uses,
            // so changes made now are applied too.
            if isRunning, appliedConfig == nil,
               let data = UserDefaults.standard.data(forKey: Self.appliedKey),
               let saved = try? JSONDecoder().decode(AppConfig.self, from: data) {
                appliedConfig = saved
            }
        } catch {
            lastError = "Couldn't read VPN settings: \(error.localizedDescription)"
        }
    }

    /// Back in front: the widget or Settings may have changed the VPN
    /// configuration since; saving over an old copy fails.
    func refresh() async {
        guard let m = manager else { return }
        try? await m.loadFromPreferences()
        setStatus(m.connection.status)
    }

    private func watch() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let m = manager else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: m.connection, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let m = self.manager else { return }
                self.setStatus(m.connection.status)
            }
        }
    }

    private func setStatus(_ s: NEVPNStatus) {
        if s != status { WidgetCenter.shared.reloadAllTimelines() }
        status = s
        if s == .connected || s == .connecting { lastError = nil }
        if s == .disconnected { fetchDisconnectError() }
        if s == .connected || s == .reasserting {
            sendLinks()
            startPolling()
        } else if s == .disconnected || s == .invalid {
            stopPolling()
            snapshot = nil
            lines = []
            lent = nil
            previousLent = nil
            borrowers = [:]
            previousBorrowed = nil
            totalDownMbps = 0
            totalUpMbps = 0
        }
    }

    private func fetchDisconnectError() {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        session.fetchLastDisconnectError { [weak self] err in
            guard let err else { return }
            Task { @MainActor in
                guard let self, self.status == .disconnected else { return }
                self.lastError = Self.explain(err)
            }
        }
    }

    private static func explain(_ err: Error) -> String {
        let ns = err as NSError
        // MQVPN_ERR_INVALID_ARG (-1) closing the tunnel: the server hands out
        // IPv6 and the packet size leaves less than 1280 bytes for it.
        if ns.domain == "org.mqvpn.app" && ns.code == -1 {
            return "The tunnel refused this packet size because your server hands out IPv6. Run the server update (tools/exit-server.sh), or set path-mtu back to 0 in your profile (Profile → Engine)."
        }
        return explain(err.localizedDescription)
    }

    static func explain(_ msg: String) -> String {
        if msg.contains("TLS") { return "The server's certificate didn't match the pin. Check the location's pin, or paste its link again." }
        if msg.contains("unresolved") { return "Couldn't find the server address. Check the location's address." }
        if msg.contains("access key") { return "The device is locked, so the server key can't be read yet. Unlock and connect again." }
        if msg.contains("not configured") { return "Add a location (your exit server) first." }
        return msg
    }

    /// Saves `config` as the VPN configuration and connects (or reconnects).
    func connect(_ config: AppConfig) async {
        testValues = [:] // a (re)connect starts from the profile
        guard let exit = config.currentExit else {
            lastError = "Add a location first: Home → Location."
            return
        }
        busy = true
        defer { busy = false }
        do {
            let order = self.order
            try await save(config, exit: exit)
            guard let m = manager else { return }
            if isRunning {
                m.connection.stopVPNTunnel()
                for _ in 0..<40 where m.connection.status != .disconnected {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            // with on-demand on, iOS may already be bringing it back up with the new settings
            let st = m.connection.status
            if st != .connecting && st != .connected && st != .reasserting {
                try m.connection.startVPNTunnel(options: TunnelStart.options)
            }
            appliedConfig = config
            UserDefaults.standard.set(order, forKey: Self.appliedOrderKey)
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: Self.appliedKey)
            }
        } catch {
            lastError = "Couldn't start: \(error.localizedDescription)"
        }
    }

    func disconnect() {
        applyTask?.cancel()
        testValues = [:]
        guard let m = manager else { return }
        // With on-demand (Stay connected) iOS would bring the tunnel straight
        // back: switch it off first. Connecting again turns it back on.
        Task {
            do {
                // a fresh copy: the widget may have switched it on since
                try await m.loadFromPreferences()
                if m.isOnDemandEnabled {
                    m.isOnDemandEnabled = false
                    try await m.saveToPreferences()
                }
            } catch {
                lastError = "iOS may turn Bondtun back on: it didn't save the change (\(error.localizedDescription)). To stop it, go to Settings → General → VPN & Device Management → VPN → Bondtun ⓘ → Connect On Demand off."
            }
            m.connection.stopVPNTunnel()
        }
    }

    /// iOS's rules for Stay connected: off on the listed Wi-Fi, and on
    /// cellular if asked, connect everywhere else (iOS uses the first rule
    /// that matches). nil: not on.
    private static func onDemandRules(_ sys: AppConfig.SystemOptions) -> [NEOnDemandRule]? {
        guard sys.onDemand else { return nil }
        var rules: [NEOnDemandRule] = []
        if !sys.pauseOnWifi.isEmpty {
            let r = NEOnDemandRuleDisconnect()
            r.interfaceTypeMatch = .wiFi
            r.ssidMatch = sys.pauseOnWifi
            rules.append(r)
        }
        if sys.pauseOnCellular {
            let r = NEOnDemandRuleDisconnect()
            r.interfaceTypeMatch = .cellular
            rules.append(r)
        }
        let connect = NEOnDemandRuleConnect()
        connect.interfaceTypeMatch = .any
        rules.append(connect)
        return rules
    }

    private static func describe(_ rules: [NEOnDemandRule]?) -> [String] {
        (rules ?? []).map { "\($0.action.rawValue) \($0.interfaceTypeMatch.rawValue) \($0.ssidMatch ?? [])" }
    }

    /// Stay connected switched on or off, or its pauses changed: iOS gets the
    /// new rules at once, without a reconnect. Switching it off always
    /// reaches iOS, running or not; switching it on waits for the next
    /// connect when Bondtun is off.
    func syncOnDemand(_ config: AppConfig) async {
        // a reconnect under way saves the configuration too: after it
        for _ in 0..<50 where busy { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard let m = manager else { return }
        let rules = Self.onDemandRules(config.systemOptions)
        try? await m.loadFromPreferences()
        let running = [.connected, .connecting, .reasserting].contains(m.connection.status)
        guard rules == nil || running else { return }
        guard m.isOnDemandEnabled != (rules != nil) || Self.describe(m.onDemandRules) != Self.describe(rules) else { return }
        m.onDemandRules = rules
        m.isOnDemandEnabled = rules != nil
        do {
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
        } catch {
            lastError = "Couldn't change Stay connected: \(error.localizedDescription)"
        }
    }

    /// The parts of `config` the tunnel actually uses, comparable as a whole.
    static func tunnelSettings(_ config: AppConfig) -> NSDictionary {
        guard let exit = config.currentExit else { return NSDictionary() }
        var d = config.providerConfiguration(for: exit)
        d["bondtun.exit"] = exit.address
        // on-demand is changed without a reconnect (syncOnDemand)
        var sys = config.systemOptions
        sys.onDemand = false
        sys.pauseOnWifi = []
        sys.pauseOnCellular = false
        d["bondtun.system"] = String(describing: sys)
        return d as NSDictionary
    }

    /// True when the running tunnel was started with different settings.
    func isStale(_ config: AppConfig) -> Bool {
        guard isRunning, let applied = appliedConfig else { return false }
        let ran = UserDefaults.standard.stringArray(forKey: Self.appliedOrderKey) ?? ["", ""]
        return ran != order || Self.tunnelSettings(applied) != Self.tunnelSettings(config)
    }

    /// Changes apply on their own: while connected, a change the tunnel uses
    /// reconnects it once the edits settle (1.5 s), so what the screens show
    /// is always what is running.
    func applyIfRunning(_ config: AppConfig) {
        guard isStale(config) else { return }
        applyTask?.cancel()
        applyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // a reconnect already under way (switching location or mode) goes first
            for _ in 0..<50 {
                guard let self, !Task.isCancelled else { return }
                if !self.busy { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled, let self, self.isStale(config) else { return }
            self.applying = true
            await self.connect(config)
            self.applying = false
        }
    }

    private func save(_ config: AppConfig, exit: Exit) async throws {
        let m = manager ?? NETunnelProviderManager()
        // the widget may have saved since; iOS refuses to save over an old copy
        if manager != nil { try? await m.loadFromPreferences() }
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".tunnel"
        proto.serverAddress = exit.host
        var settings = config.providerConfiguration(for: exit)
        linkPicks.merged(into: &settings)
        let oldRef = proto.passwordReference
        let oldBackupRef = BackupServerSettings(providerConfiguration: proto.providerConfiguration)?.keyRef
        let newRef = try PSKStore.add(exit.key)
        proto.passwordReference = newRef
        var newBackupRef: Data?
        if var backup = BackupServerSettings(providerConfiguration: settings), let b = config.backupExit {
            do {
                newBackupRef = try PSKStore.add(b.key)
            } catch {
                PSKStore.delete(newRef)
                throw error
            }
            backup.keyRef = newBackupRef
            backup.merged(into: &settings)
        }
        proto.providerConfiguration = settings
        // Profile [General]: include-all-networks (kill-switch turns it on) and
        // what stays outside it. The exclude options only mean something with
        // it on; otherwise they keep iOS's own defaults.
        let sys = config.systemOptions
        proto.includeAllNetworks = sys.includeAllNetworks
        proto.excludeLocalNetworks = sys.includeAllNetworks && sys.excludeLocalNetworks
        if sys.includeAllNetworks {
            if #available(iOS 16.4, *) {
                proto.excludeAPNs = sys.excludeAPNs
                proto.excludeCellularServices = sys.excludeCellularServices
            }
            if #available(iOS 17.4, *) {
                proto.excludeDeviceCommunication = sys.excludeDeviceCommunication
            }
        }
        proto.enforceRoutes = sys.enforceRoutes
        proto.disconnectOnSleep = sys.disconnectOnSleep
        m.protocolConfiguration = proto
        let rules = Self.onDemandRules(sys)
        m.onDemandRules = rules
        m.isOnDemandEnabled = rules != nil
        m.localizedDescription = "Bondtun"
        m.isEnabled = true
        do {
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
        } catch {
            PSKStore.delete(newRef)
            PSKStore.delete(newBackupRef)
            throw error
        }
        if oldRef != newRef { PSKStore.delete(oldRef) }
        if oldBackupRef != newBackupRef { PSKStore.delete(oldBackupRef) }
        if manager == nil {
            manager = m
            watch()
        }
    }

    // MARK: live numbers

    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func stopPolling() {
        poller?.cancel()
        poller = nil
        previous = nil
        loss.reset()
        recentLossPct = nil
        totalLossPct = nil
    }

    /// Test mode: tries `value` for `id` on the running tunnel, with whatever
    /// else is being tried (nil puts that one back to the profile's).
    @discardableResult
    func tryLive(_ id: String, _ value: String?, config: AppConfig) async -> Bool {
        var next = testValues
        next[id] = value
        guard await sendLive(TestModeMessage.live(config, trying: next)) else { return false }
        testValues = next
        return true
    }

    /// Test mode: back to the profile's own numbers.
    func undoTest(config: AppConfig) async {
        _ = await sendLive(TestModeMessage.live(config, trying: [:]))
        testValues = [:]
    }

    /// Test mode: what was tried went into the profile.
    func testKept() { testValues = [:] }

    /// Changes the links and applies it at once, without reconnecting.
    func changeLinks(_ change: (inout LinkPicks) -> Void) {
        var next = linkPicks
        change(&next)
        next.changed = Date().timeIntervalSince1970
        linkPicks = next
        next.save()
        sendLinks()
    }

    /// Also on connecting: a change made while the VPN was off.
    private func sendLinks() {
        guard linkPicks.changed > 0, let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected || session.status == .reasserting else { return }
        try? session.sendProviderMessage(linkPicks.encodeMessage())
    }

    private func sendLive(_ message: TestModeMessage) async -> Bool {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected || session.status == .reasserting else { return false }
        let reply: Data? = await withCheckedContinuation { cont in
            do {
                try session.sendProviderMessage(message.encode()) { cont.resume(returning: $0) }
            } catch {
                cont.resume(returning: nil)
            }
        }
        return reply != nil
    }

    /// The Wi-Fi Aware test inside the tunnel; nil: the tunnel isn't on.
    func aware(_ ask: AwareAsk) async -> AwareReport? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected || session.status == .reasserting else { return nil }
        let reply: Data? = await withCheckedContinuation { cont in
            do {
                try session.sendProviderMessage(ask.encode()) { cont.resume(returning: $0) }
            } catch {
                cont.resume(returning: nil)
            }
        }
        return reply.flatMap(AwareReport.decode)
    }

    private func poll() async {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected || session.status == .reasserting else { return }
        let data: Data? = await withCheckedContinuation { cont in
            do {
                try session.sendProviderMessage(SnapshotRequest.encode(cursor: nil)) { cont.resume(returning: $0) }
            } catch {
                cont.resume(returning: nil)
            }
        }
        guard let data, let snap = try? ProviderMessage.decode(data) else { return }
        snapshot = snap
        let now = snap.timestamp
        if let st = snap.stats {
            loss.add(time: now, sent: st.dgramSent, lost: st.dgramLost)
            recentLossPct = loss.recentPct
            totalLossPct = loss.totalPct
        }
        let current = snap.extras?.lines ?? []
        var rates: [LineRate] = []
        var down = 0.0, up = 0.0
        for l in current {
            var r = (down: 0.0, up: 0.0)
            if let prev = previous, now > prev.time {
                r = LineRates.rate(l, before: prev.counts, dt: now - prev.time)
            }
            down += r.down
            up += r.up
            rates.append(LineRate(key: LineRates.key(l), name: l.name, kind: l.kind, status: l.status,
                                  srttMs: l.srttMs, downMbps: r.down, upMbps: r.up,
                                  downMB: Double(l.rxBytes) / 1e6, upMB: Double(l.txBytes) / 1e6))
        }
        previous = (time: now, counts: LineRates.counts(current))
        lines = rates
        if let s = snap.extras?.sharing, s.on {
            var r = (down: 0.0, up: 0.0)
            if let p = previousLent, now > p.time, s.downBytes >= p.down, s.upBytes >= p.up {
                let mbit = 8 / 1e6 / (now - p.time)
                r = (down: Double(s.downBytes - p.down) * mbit, up: Double(s.upBytes - p.up) * mbit)
            }
            lent = r
            previousLent = (time: now, down: s.downBytes, up: s.upBytes)
            let by = Dictionary((s.borrowers ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            borrowers = by.mapValues { b in
                guard let last = previousBorrowed, now > last.time, let p = last.by[b.name],
                      b.downBytes >= p.downBytes, b.upBytes >= p.upBytes else { return (0, 0) }
                let mbit = 8 / 1e6 / (now - last.time)
                return (Double(b.downBytes - p.downBytes) * mbit, Double(b.upBytes - p.upBytes) * mbit)
            }
            previousBorrowed = (time: now, by: by)
        } else {
            lent = nil
            previousLent = nil
            borrowers = [:]
            previousBorrowed = nil
        }
        totalDownMbps = down
        totalUpMbps = up
        network = snap.extras?.network ?? []
        networkSelfID = snap.extras?.networkSelfID
        if let e = snap.extras?.events, e != events { events = e }
    }
}
