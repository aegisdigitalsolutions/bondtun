import SwiftUI

struct MoreView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var dnsText = ""
    @State private var confirmReset = false

    private var engine: Binding<EngineConfig> { $store.config.engine }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("1.1.1.1, 1.0.0.1", text: $dnsText)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled(true)
                        .onSubmit(saveDNS)
                    Menu("Use a preset") {
                        Button("Cloudflare (1.1.1.1)") { setDNS(["1.1.1.1", "1.0.0.1"]) }
                        Button("Google (8.8.8.8)") { setDNS(["8.8.8.8", "8.8.4.4"]) }
                        Button("Quad9 (9.9.9.9)") { setDNS(["9.9.9.9", "149.112.112.112"]) }
                        Button("Cloudflare, blocks malware (1.1.1.2)") { setDNS(["1.1.1.2", "1.0.0.2"]) }
                    }
                } header: {
                    Text("DNS")
                } footer: {
                    Text("Which servers look up website names while you're connected. Lookups travel through the exit server, so your carrier can't see them.")
                }

                Section {
                    Toggle("Give each TCP connection its own stream", isOn: engine.hybridTCP)
                    Toggle("Smooth out video and web (QUIC)", isOn: engine.reorderQUIC)
                } header: {
                    Text("Engine")
                } footer: {
                    Text("The first carries web pages, downloads and uploads as separate streams across the lanes, which keeps uploads steady. The second waits a moment for out-of-order packets so streaming apps don't stutter. Leave both on unless something misbehaves.")
                }

                Section {
                    Picker("Packet size", selection: engine.packetSize) {
                        ForEach(PacketSize.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Reconnect by itself", isOn: engine.autoReconnect)
                } header: {
                    Text("Connection")
                } footer: {
                    Text("If pages half-load or hang, try Safe for double tunnels: your S26 already runs its own VPN, and big packets inside two tunnels can get dropped.")
                }

                Section {
                    NavigationLink("Licenses") { LicensesView() }
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Self.version).foregroundColor(.secondary)
                    }
                    Button("Reset all settings", role: .destructive) { confirmReset = true }
                } header: {
                    Text("About")
                } footer: {
                    Text("Bondtun's multipath engine is mqvpn (Apache-2.0), with Bondtun's own app, line sharing and rules on top.")
                }
            }
            .navigationTitle("More")
            .onAppear { dnsText = store.config.engine.dns.joined(separator: ", ") }
            .confirmationDialog("Reset every setting, location and rule?", isPresented: $confirmReset,
                                titleVisibility: .visible) {
                Button("Reset", role: .destructive) { store.config = AppConfig() }
            }
        }
    }

    private func saveDNS() {
        let list = dnsText.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { String($0) }
            .filter { s in
                var a4 = in_addr(), a6 = in6_addr()
                return inet_pton(AF_INET, s, &a4) == 1 || inet_pton(AF_INET6, s, &a6) == 1
            }
        if !list.isEmpty { store.config.engine.dns = list }
        dnsText = store.config.engine.dns.joined(separator: ", ")
    }

    private func setDNS(_ list: [String]) {
        store.config.engine.dns = list
        dnsText = list.joined(separator: ", ")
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
