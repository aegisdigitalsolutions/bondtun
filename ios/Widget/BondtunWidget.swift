// Bondtun's Home Screen widget: is the tunnel up, and one button that
// (re)connects it. iOS refreshes a widget when it likes (40 to 70 times a day
// at most), so it shows when it last looked. Keeping the tunnel up is not its
// job: Connect On Demand does that (TunnelService.onDemandRules).
import AppIntents
import NetworkExtension
import SwiftUI
import WidgetKit

@main
struct BondtunWidgets: WidgetBundle {
    var body: some Widget { StatusWidget() }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "bondtun.status", provider: StatusProvider()) { entry in
            StatusView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Bondtun")
        .description("Shows if Bondtun is up. Tap the button to reconnect.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct StatusEntry: TimelineEntry {
    let date: Date
    /// nil: Bondtun has no VPN configuration on this device yet.
    let status: NEVPNStatus?
}

struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: .now, status: .connected) }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        Task { completion(StatusEntry(date: .now, status: await WidgetTunnel.status())) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        Task {
            let entry = StatusEntry(date: .now, status: await WidgetTunnel.status())
            // still on its way: look again soon; else as often as iOS allows
            let settled = entry.status == .connected || entry.status == .disconnected || entry.status == nil
            completion(Timeline(entries: [entry], policy: .after(.now + (settled ? 900 : 300))))
        }
    }
}

struct StatusView: View {
    let entry: StatusEntry

    private var up: Bool { entry.status == .connected }

    private var title: String {
        switch entry.status {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .reasserting: return "Reconnecting…"
        case .disconnecting: return "Disconnecting…"
        case .disconnected: return "Off"
        default: return "Not set up"
        }
    }

    private var button: String {
        entry.status == .disconnected || entry.status == .disconnecting ? "Connect" : "Reconnect"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: up ? "checkmark.circle.fill" : "power.circle.fill")
                    .foregroundStyle(up ? Color.green : Color.secondary)
                Text("Bondtun").font(.subheadline).foregroundStyle(.secondary)
            }
            Text(title)
                .font(.title3.weight(.semibold))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text("at \(entry.date, style: .time)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if entry.status == nil || entry.status == .invalid {
                Text("Open Bondtun once to set it up.").font(.caption)
            } else {
                Button(intent: ReconnectIntent()) {
                    Text(button).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

/// Runs in the widget, without opening the app. iOS redraws the widget after it.
struct ReconnectIntent: AppIntent {
    static let title: LocalizedStringResource = "Reconnect Bondtun"
    static let description = IntentDescription("Connects Bondtun, or reconnects it if it is on.")

    func perform() async throws -> some IntentResult {
        try await WidgetTunnel.reconnect()
        return .result()
    }
}

enum WidgetTunnel {
    private static func manager() async throws -> NETunnelProviderManager? {
        try await NETunnelProviderManager.loadAllFromPreferences().first
    }

    static func status() async -> NEVPNStatus? {
        (try? await manager())?.connection.status
    }

    /// The configuration is the one the app saved last; only the app changes
    /// what is in it.
    static func reconnect() async throws {
        guard let m = try await manager() else { return }
        // Turned off in the app: its on-demand rules are still there, only
        // switched off. Connecting switches them on again, as in the app.
        let onDemand = !(m.onDemandRules ?? []).isEmpty
        if !m.isEnabled || m.isOnDemandEnabled != onDemand {
            m.isEnabled = true
            m.isOnDemandEnabled = onDemand
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
        }
        if m.connection.status != .disconnected && m.connection.status != .invalid {
            m.connection.stopVPNTunnel()
            // the tunnel takes up to 6 s to shut down in order
            await wait(m, tenths: 70) { $0 == .disconnected || $0 == .connecting }
        }
        // with on-demand, iOS may already be bringing it back
        if m.connection.status == .disconnected {
            try m.connection.startVPNTunnel(options: TunnelStart.options)
        }
        await wait(m, tenths: 100) { $0 == .connected }
    }

    private static func wait(_ m: NETunnelProviderManager, tenths: Int, until done: (NEVPNStatus) -> Bool) async {
        for _ in 0..<tenths where !done(m.connection.status) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
