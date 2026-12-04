// Talks to iOS's VPN settings and to the running tunnel: saves the current
// configuration, starts/stops/reconnects, and polls live numbers once a second.
import Foundation
import NetworkExtension

struct LineRate: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let kind: String
    let status: Int32
    let srttMs: Int32
    let downMbps: Double
    let upMbps: Double
    let downMB: Double
    let upMB: Double
}

@MainActor
final class TunnelService: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var snapshot: TunnelSnapshot?
    @Published private(set) var lines: [LineRate] = []
    @Published private(set) var totalDownMbps = 0.0
    @Published private(set) var totalUpMbps = 0.0
    @Published private(set) var lastError: String?
    @Published private(set) var busy = false
    /// The configuration the running tunnel was started with.
    @Published private(set) var appliedConfig: AppConfig?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var poller: Task<Void, Never>?
    private var previous: (time: Double, bytes: [String: (tx: UInt64, rx: UInt64)])?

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
        } catch {
            lastError = "Couldn't read VPN settings: \(error.localizedDescription)"
        }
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
        status = s
        if s == .connected || s == .connecting { lastError = nil }
        if s == .disconnected { fetchDisconnectError() }
        if s == .connected || s == .reasserting {
            startPolling()
        } else if s == .disconnected || s == .invalid {
            stopPolling()
            snapshot = nil
            lines = []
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
        let msg = err.localizedDescription
        if msg.contains("TLS") { return "The server's certificate didn't match the pin. Check the location's pin, or paste its link again." }
        if msg.contains("unresolved") { return "Couldn't find the server address. Check the location's address." }
        if msg.contains("access key") { return "The device is locked, so the server key can't be read yet. Unlock and connect again." }
        if msg.contains("not configured") { return "Add a location (your exit server) first." }
        return msg
    }

    /// Saves `config` as the VPN configuration and connects (or reconnects).
    func connect(_ config: AppConfig) async {
        guard let exit = config.currentExit else {
            lastError = "Add a location first: Home → Location."
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await save(config, exit: exit)
            guard let m = manager else { return }
            if isRunning {
                m.connection.stopVPNTunnel()
                for _ in 0..<40 where m.connection.status != .disconnected {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            try m.connection.startVPNTunnel()
            appliedConfig = config
        } catch {
            lastError = "Couldn't start: \(error.localizedDescription)"
        }
    }

    func disconnect() {
        manager?.connection.stopVPNTunnel()
    }

    private func save(_ config: AppConfig, exit: Exit) async throws {
        let m = manager ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".tunnel"
        proto.serverAddress = exit.host
        proto.providerConfiguration = config.providerConfiguration(for: exit)
        let oldRef = proto.passwordReference
        let newRef = try PSKStore.add(exit.key)
        proto.passwordReference = newRef
        // Security mode: the kill switch also stops apps from going around the
        // tunnel while it reconnects. The local network (the S26 hotspot) stays reachable.
        let kill = config.mode == .security
        proto.includeAllNetworks = kill
        proto.excludeLocalNetworks = kill
        m.protocolConfiguration = proto
        m.localizedDescription = "Bondtun"
        m.isEnabled = true
        do {
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
        } catch {
            PSKStore.delete(newRef)
            throw error
        }
        if oldRef != newRef { PSKStore.delete(oldRef) }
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
        var bytes: [String: (tx: UInt64, rx: UInt64)] = [:]
        var rates: [LineRate] = []
        var down = 0.0, up = 0.0
        for l in snap.extras?.lines ?? [] {
            bytes[l.name] = (tx: l.txBytes, rx: l.rxBytes)
            var d = 0.0, u = 0.0
            if let prev = previous, let pb = prev.bytes[l.name], now > prev.time {
                let dt = now - prev.time
                d = Double(l.rxBytes &- min(pb.rx, l.rxBytes)) * 8 / 1e6 / dt
                u = Double(l.txBytes &- min(pb.tx, l.txBytes)) * 8 / 1e6 / dt
            }
            down += d
            up += u
            rates.append(LineRate(name: l.name, kind: l.kind, status: l.status, srttMs: l.srttMs,
                                  downMbps: d, upMbps: u,
                                  downMB: Double(l.rxBytes) / 1e6, upMB: Double(l.txBytes) / 1e6))
        }
        previous = (time: now, bytes: bytes)
        lines = rates
        totalDownMbps = down
        totalUpMbps = up
    }
}
