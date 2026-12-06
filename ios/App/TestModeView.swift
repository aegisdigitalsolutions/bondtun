// Bondtun test mode: try settings on the running tunnel, live and unsaved,
// then keep them in the profile or undo.
import SwiftUI

struct TestModeView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService

    /// The numbers that shape sending with the congestion in use.
    private var ccSection: String { store.config.string(K.congestion).lowercased() == "bbr" ? "BBR" : "BBR2" }
    private var limitKeys: [ProfileKey] {
        [K.uploadLimit, K.followPercent, K.followWindow, K.followStart, K.uploadBurst].compactMap { ProfileKeys.byID[$0] }
    }

    var body: some View {
        Form {
            Section {
                if tunnel.isRunning {
                    Text(tunnel.testValues.isEmpty ? "Running on your profile."
                         : "\(tunnel.testValues.count) settings live, not saved.")
                    Text(String(format: "Now %.1f down · %.1f up Mbps", tunnel.totalDownMbps, tunnel.totalUpMbps))
                        .foregroundColor(.secondary)
                    if let budget = tunnel.snapshot?.extras?.uploadBudgetMbps {
                        Text(String(format: "Upload budget %.1f Mbps · got through %.1f", budget,
                                    tunnel.snapshot?.extras?.uploadConfirmedMbps ?? 0))
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("Connect first: test mode changes the running tunnel.")
                }
            } footer: {
                Text("A value you try takes effect on the next packet, without reconnecting, and isn't saved. "
                     + "Keep puts what you tried in your profile; Undo goes back to it. A reconnect also goes back to your profile.")
            }
            Section("Limits") {
                ForEach(limitKeys) { TestRow(key: $0) }
            }
            Section {
                ForEach(ProfileKeys.keys(in: ccSection)) { TestRow(key: $0) }
            } header: {
                Text(ccSection)
            } footer: {
                Text("Congestion is \(store.config.string(K.congestion)): these numbers shape what this phone sends with it. "
                     + "An empty one is the protocol's own.")
            }
            if !tunnel.testValues.isEmpty {
                Section {
                    Button("Keep in my profile") { keep() }
                    Button("Undo, back to my profile", role: .destructive) {
                        Task { await tunnel.undoTest(config: store.config) }
                    }
                }
            }
        }
        .navigationTitle("Test mode")
    }

    private func keep() {
        for (id, value) in tunnel.testValues { store.config.set(id, value) }
        tunnel.testKept()
    }
}

/// One setting: what is in effect, and a value to try.
private struct TestRow: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    let key: ProfileKey
    @State private var draft = ""
    @State private var error: String?

    /// The profile's value, else its default, else the protocol's.
    private var profileValue: String {
        store.config.isSet(key.id) ? store.config.string(key.id) : (key.defaultValue ?? key.protocolValue ?? "")
    }
    private var inEffect: String { tunnel.testValues[key.id] ?? profileValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(key.name).font(.body.monospaced())
                if tunnel.testValues[key.id] != nil { Pill(text: "testing", color: .orange) }
                Spacer()
                Text(inEffect.isEmpty ? "–" : inEffect).font(.callout.monospaced()).foregroundColor(.secondary)
            }
            HStack {
                TextField(profileValue.isEmpty ? "value" : profileValue, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Try") { attempt(draft.trimmingCharacters(in: .whitespaces)) }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || !tunnel.isRunning)
                if tunnel.testValues[key.id] != nil {
                    Button("Reset") { attempt(nil) }
                }
            }
            if let error { Text(error).font(.caption).foregroundColor(.red) }
        }
        .padding(.vertical, 2)
    }

    private func attempt(_ value: String?) {
        if let value, let problem = key.problem(value) {
            error = problem
            return
        }
        error = nil
        Task {
            if await tunnel.tryLive(key.id, value, config: store.config) {
                draft = ""
            } else {
                error = "The tunnel didn't take it. Is it connected?"
            }
        }
    }
}

/// Home: while something is being tried, say so, with keep and undo.
struct TestModeBanner: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        if !tunnel.testValues.isEmpty {
            Section {
                Label("Test mode: \(tunnel.testValues.count) settings live, not saved", systemImage: "testtube.2")
                HStack {
                    Button("Keep") {
                        for (id, value) in tunnel.testValues { store.config.set(id, value) }
                        tunnel.testKept()
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button("Undo", role: .destructive) {
                        Task { await tunnel.undoTest(config: store.config) }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}
