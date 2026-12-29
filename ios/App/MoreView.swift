import SwiftUI

struct MoreView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Every setting now lives in your profile: Profile tab → General, Engine, Lines, Rules, or Edit as text.")
                        .font(.footnote)
                    Button("Reset this profile to the full default", role: .destructive) { confirmReset = true }
                } header: {
                    Text("Settings")
                } footer: {
                    Text("Reset keeps the profile's locations, rules, team key and device name; every other setting goes back to its default.")
                }

                SwitchesSection()

                Section {
                    NavigationLink("Drops and reconnects") { DropsView() }
                } footer: {
                    Text("When Bondtun went down on this device, and why.")
                }

                Section {
                    NavigationLink("Licenses") { LicensesView() }
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Self.version).foregroundColor(.secondary)
                    }
                } header: {
                    Text("About")
                } footer: {
                    Text("Bondtun's multipath engine is mqvpn (Apache-2.0), with Bondtun's own app, profiles, line sharing and rules on top.")
                }
            }
            .navigationTitle("More")
            .confirmationDialog("Reset \(store.activeName) to the full default?", isPresented: $confirmReset,
                                titleVisibility: .visible) {
                Button("Reset", role: .destructive) { store.resetToDefault() }
            }
        }
    }

    static var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

/// The parts of Bondtun that act by themselves, each with its own switch. The
/// S26 app's More screen has the same ones, in the same order.
private struct SwitchesSection: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    // on this device only, never in a profile: a profile can't turn them on
    @AppStorage(ServerControlSwitch.buttons) private var serverButtons = false
    @AppStorage(ServerControlSwitch.terminal) private var serverTerminal = false

    var body: some View {
        Section {
            row("Stay connected", "Bondtun comes back by itself after a drop, a restart or an app update.",
                on: store.config.bool(K.onDemand)) { store.config.set(K.onDemand, $0 ? "true" : "false") }
            row("Internet over Bluetooth", "An extra line for uploads while a phone shares its internet over Bluetooth.",
                on: store.config.string(K.bluetooth) != "off") { store.config.set(K.bluetooth, $0 ? nil : "off") }
            row("Calls on their own line", "While you talk in an app, everything else uses the other lines, if they can carry it.",
                on: store.config.string(K.callLine) != "off") { store.config.set(K.callLine, $0 ? nil : "off") }
            row("Move uploads off a weak line", "When a line can barely send, uploads go on a better one.",
                on: store.config.bool(K.rescueUploads)) { store.config.set(K.rescueUploads, $0 ? nil : "false") }
            row("Lighter download confirmations", "Keeps downloads fast when the upload is weak.",
                on: store.config.bool(K.thinConfirmations)) { store.config.set(K.thinConfirmations, $0 ? nil : "false") }
            row("Switch to the backup server by itself", switchNote,
                on: store.config.bool(K.autoSwitch)) { store.config.set(K.autoSwitch, $0 ? "true" : nil) }
            if #available(iOS 26.0, *) {
                row("Wi-Fi Aware test", "Try linking your devices with no hotspot, and pair them. Lines over it: the Links screen.",
                    on: store.config.bool(K.wifiAware)) { on in
                    store.config.set(K.wifiAware, on ? "true" : nil)
                    if !on { stopAware() }
                }
                if store.config.bool(K.wifiAware) {
                    NavigationLink("Open the Wi-Fi Aware test") { AwareTestView() }
                }
            }
            row("Server buttons", "Your server's status, log, restart and update, from here.",
                on: serverButtons) { serverButtons = $0; lockServerIfOff() }
            row("Server terminal", "Type anything on your server, like Termius.",
                on: serverTerminal) { serverTerminal = $0; lockServerIfOff() }
            if serverButtons || serverTerminal {
                NavigationLink("Open Server") { ServerControlView() }
            }
        } header: {
            Text("Switches")
        } footer: {
            Text("For this device only, and kept when the profile updates. While connected, a change reconnects once (the Wi-Fi Aware test and the two server ones don't). Which line calls use is in Profile → Lines. Links to other devices have their own switches on the Links screen.")
        }
    }

    private func lockServerIfOff() {
        if !serverButtons && !serverTerminal { ServerControl.shared.lock() }
    }

    /// Switched off: a test still running ends, in the app and in the tunnel.
    @available(iOS 26.0, *)
    private func stopAware() {
        Task {
            _ = await AwareLinkTest.shared.handle(AwareAsk(action: .stop), place: "App")
            _ = await tunnel.aware(AwareAsk(action: .stop))
        }
    }

    private var switchNote: String {
        guard let b = store.config.backupExit else { return "When your server doesn't answer for 20 seconds. Pick a backup server in Location first." }
        return "To \(b.name), when your server doesn't answer for 20 seconds. You go back by hand."
    }

    private func row(_ title: String, _ detail: String, on: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: set)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct LicensesView: View {
    var body: some View {
        ScrollView {
            Text(Self.text)
                .font(.footnote.monospaced())
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Licenses")
    }

    static let text = """
    Bondtun includes the mqvpn multipath engine
    Copyright (c) 2026 mp0rta and mqvpn contributors
    https://github.com/mp0rta/mqvpn
    Licensed under the Apache License, Version 2.0.
    Bondtun modified mqvpn's iOS tunnel files (marked in each file).

    mqvpn includes:
    • xquic (mp0rta fork of alibaba/xquic), Copyright (c) 2022 Alibaba Group Holding Limited, Apache License 2.0
    • lwIP, Copyright (c) 2001-2002 Swedish Institute of Computer Science, BSD-3-Clause
    • BoringSSL, Copyright The BoringSSL Authors, OpenSSL / ISC licenses

    Server control includes:
    • xterm.js, Copyright (c) 2017-2019 The xterm.js authors, 2014-2016 SourceLair Private Company, 2012-2013 Christopher Jeffrey, MIT License
    • Go and golang.org/x/crypto, Copyright The Go Authors, BSD-3-Clause

    Apache License 2.0: you may not use these files except in compliance with
    the License. You may obtain a copy at
    http://www.apache.org/licenses/LICENSE-2.0
    Software distributed under the License is distributed on an "AS IS" BASIS,
    WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
    """
}
