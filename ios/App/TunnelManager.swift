import Foundation
import NetworkExtension

@MainActor
final class TunnelManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var stats = ""
    @Published var lastError = ""

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let conn = note.object as? NEVPNConnection else { return }
            Task { @MainActor in self?.status = conn.status }
        }
        Task { await load() }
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

    func saveAndConnect(config: [String: Any]) async {
        lastError = ""
        let m = manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".tunnel"
        proto.serverAddress = config["server"] as? String ?? "bondtun"
        proto.providerConfiguration = config
        // Security profile: kill switch. Nothing leaves outside the tunnel
        // (the tunnel's own line traffic and the local hotspot network excepted).
        let killSwitch = config["killSwitch"] as? Bool ?? false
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

    func refreshStats() {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected
        else {
            stats = ""
            return
        }
        try? session.sendProviderMessage(Data("stats".utf8)) { [weak self] data in
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            Task { @MainActor in self?.stats = text }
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
