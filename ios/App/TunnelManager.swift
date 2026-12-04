import Foundation
import NetworkExtension

struct LaneStat: Codable, Identifiable {
    var id: String { name }
    let name: String
    let role: String
    let up: Bool
    let rttMs: Int
    let loss: Double
    let share: Double
    let downMbps: Double
    let upMbps: Double
    let downMB: Int
    let upMB: Int
}

struct BondStats: Codable {
    let mode: String
    let connections: Int
    let lanes: [LaneStat]?
    var errors: [String: String]?
}

@MainActor
final class TunnelManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var stats: BondStats?
    @Published var lastError = ""

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let conn = note.object as? NEVPNConnection else { return }
            Task { @MainActor in
                self?.status = conn.status
                if conn.status == .disconnected { self?.fetchDisconnectError() }
            }
        }
        Task { await load() }
    }

    var isActive: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    func load() async {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = all.first
            status = manager?.connection.status ?? .invalid
        } catch {
            lastError = error.localizedDescription
        }
    }

    func saveAndConnect(config: [String: Any], killSwitch: Bool) async {
        lastError = ""
        let m = manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".tunnel"
        proto.serverAddress = "Bondtun"
        proto.providerConfiguration = config
        // Kill switch: nothing leaves outside the tunnel (the tunnel's own
        // line traffic and the local hotspot network excepted).
        proto.includeAllNetworks = killSwitch
        proto.excludeLocalNetworks = true
        m.protocolConfiguration = proto
        m.localizedDescription = "Bondtun"
        m.isEnabled = true
        do {
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
            manager = m
            if m.connection.status == .connected || m.connection.status == .connecting {
                m.connection.stopVPNTunnel()
                try await Task.sleep(nanoseconds: 800_000_000)
            }
            try m.connection.startVPNTunnel()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func disconnect() {
        manager?.connection.stopVPNTunnel()
    }

    /// Why the tunnel stopped (bad config, unreachable exit...).
    private func fetchDisconnectError() {
        manager?.connection.fetchLastDisconnectError { [weak self] err in
            guard let err = err else { return }
            Task { @MainActor in self?.lastError = err.localizedDescription }
        }
    }

    func refreshStats() {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected
        else {
            stats = nil
            return
        }
        try? session.sendProviderMessage(Data("json".utf8)) { [weak self] data in
            let s = data.flatMap { try? JSONDecoder().decode(BondStats.self, from: $0) }
            Task { @MainActor in self?.stats = s }
        }
    }
}

extension NEVPNStatus {
    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnecting: return "Disconnecting…"
        case .reasserting: return "Reconnecting…"
        case .disconnected: return "Disconnected"
        case .invalid: return "Not set up"
        @unknown default: return "Unknown"
        }
    }
}
