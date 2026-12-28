import SwiftUI

/// The tunnel's own log of drops and reconnects (TunnelLog), newest first.
struct DropsView: View {
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        List {
            Section {
                if tunnel.events.isEmpty {
                    Text(tunnel.isRunning ? "Nothing yet." : "Connect Bondtun to see its log.")
                        .foregroundColor(.secondary)
                }
                ForEach(Array(tunnel.events.reversed().enumerated()), id: \.offset) { _, e in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(e.title)
                                .font(.body.weight(.medium))
                                .foregroundColor(e.isTrouble ? .btBad : .primary)
                            Spacer()
                            Text(Date(timeIntervalSince1970: e.at), format: .dateTime.month().day().hour().minute().second())
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        if !e.detail.isEmpty { Hint(e.detail) }
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("If all your devices lost the server at the same minute, it was the server. If only this one did, it was this device or its signal.")
            }
        }
        .navigationTitle("Drops and reconnects")
    }
}
