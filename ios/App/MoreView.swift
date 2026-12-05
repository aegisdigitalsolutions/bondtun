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
                    Toggle("DNS boost: ask on every line at once", isOn: engine.dnsBoost)
                    TextField("1.1.1.1, 8.8.8.8, …", text: $dnsText, axis: .vertical)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled(true)
                        .onSubmit(saveDNS)
                    Button("Save servers", action: saveDNS)
                        .disabled(dnsText == store.config.engine.dns.joined(separator: ", "))
                    Menu("Use a preset") {
                        ForEach(DNSPreset.allCases) { p in
                            Button(p.title) { setDNS(p.servers) }
                        }
                    }
                } header: {
                    Text("DNS")
                } footer: {
                    Text("DNS boost sends each lookup out on every line at the same time and uses whichever answer comes back first, so one slow line never slows down opening a page. List up to 8 servers, fastest first; the rest are backups the phone moves to if one is slow or down. Lookups travel through the exit server, so your carrier can't see them.")
                }

                Section {
                    Toggle("Give each TCP connection its own stream", isOn: engine.hybridTCP)
                    Toggle("Smooth out video and web (QUIC)", isOn: engine.reorderQUIC)
                } header: {
                    Text("Engine")
                } footer: {
                    Text("The first is off by default: it holds each upload in a big buffer on this phone, which made the delay during uploads climb to seconds, and tests showed no speed gain. The second waits a moment for out-of-order packets so streaming apps don't stutter; leave it on.")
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
        if !list.isEmpty { store.config.engine.dns = Array(list.prefix(8)) }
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
