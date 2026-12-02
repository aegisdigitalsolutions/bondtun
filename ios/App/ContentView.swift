import SwiftUI

struct ContentView: View {
    @StateObject private var tm = TunnelManager()

    @AppStorage("server") private var server = ""
    @AppStorage("psk") private var psk = ""
    @AppStorage("tunIP") private var tunIP = "10.77.0.2"
    @AppStorage("s26") private var s26 = "auto"
    @AppStorage("useCell") private var useCell = true

    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        Circle()
                            .fill(tm.status == .connected ? Color.green : Color.gray)
                            .frame(width: 10, height: 10)
                        Text(tm.status.label)
                    }
                    if tm.status == .connected || tm.status == .connecting || tm.status == .reasserting {
                        Button("Disconnect", role: .destructive) { tm.disconnect() }
                    } else {
                        Button("Save & Connect") {
                            Task { await tm.saveAndConnect(config: currentConfig) }
                        }
                        .disabled(psk.isEmpty || server.isEmpty)
                    }
                    if !tm.lastError.isEmpty {
                        Text(tm.lastError).foregroundColor(.red).font(.footnote)
                    }
                }

                Section(header: Text("Server")) {
                    TextField("ip:port", text: $server)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    SecureField("Key (psk)", text: $psk)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("Tunnel address", text: $tunIP)
                        .keyboardType(.decimalPad)
                }

                Section(header: Text("Paths"),
                        footer: Text("S26: \"auto\" finds the hotspot by itself. Type an IP to force one, or \"off\" to use plain Wi-Fi instead of the S26 proxy.")) {
                    TextField("S26 (auto / IP / off)", text: $s26)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Toggle("Bond iPhone cellular", isOn: $useCell)
                }

                if !tm.stats.isEmpty {
                    Section(header: Text("Live paths")) {
                        Text(tm.stats)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Bondtun")
        }
        .navigationViewStyle(.stack)
        .onReceive(tick) { _ in tm.refreshStats() }
    }

    private var currentConfig: [String: Any] {
        ["server": server, "psk": psk, "tunIP": tunIP, "s26": s26, "useCell": useCell]
    }
}
