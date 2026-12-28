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

                if #available(iOS 26.0, *) {
                    Section {
                        NavigationLink("Wi-Fi Aware test") { AwareTestView() }
                    } footer: {
                        Text("Can your devices link to each other without a hotspot? Does nothing until you start it.")
                    }
                }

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

    Apache License 2.0: you may not use these files except in compliance with
    the License. You may obtain a copy at
    http://www.apache.org/licenses/LICENSE-2.0
    Software distributed under the License is distributed on an "AS IS" BASIS,
    WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
    """
}
