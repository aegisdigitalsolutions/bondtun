import SwiftUI

struct ContentView: View {
    @StateObject private var tm = TunnelManager()

    @AppStorage("server") private var server = ""
    @AppStorage("psk") private var psk = ""
    @AppStorage("tunIP") private var tunIP = "10.77.0.2"
    @AppStorage("s26") private var s26 = "auto"
    @AppStorage("useCell") private var useCell = true
    @AppStorage("mode") private var mode = 2
    @AppStorage("cellRole") private var cellRole = "bond"
    @AppStorage("s26Link") private var s26Link = "proxy"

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
                        footer: Text("S26: \"auto\" finds the hotspot by itself. Relay app = the Bondtun app on the S26 (bonds its T-Mobile line and its Wi-Fi, e.g. the AT&T box). sing-box proxy = the old way.")) {
                    TextField("S26 (auto / IP / off)", text: $s26)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Picker("S26 link", selection: $s26Link) {
                        Text("Relay app").tag("relay")
                        Text("sing-box proxy").tag("proxy")
                    }
                    Picker("iPhone cellular", selection: $cellRole) {
                        Text("Bond").tag("bond")
                        Text("Backup").tag("backup")
                        Text("Off").tag("off")
                    }
                }

                Section(header: Text("Mode"),
                        footer: Text(modeHelp)) {
                    Picker("Mode", selection: $mode) {
                        Text("Streaming").tag(2)
                        Text("Speed").tag(1)
                        Text("Redundant").tag(3)
                    }
                    .pickerStyle(.segmented)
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
        ["server": server, "psk": psk, "tunIP": tunIP, "s26": s26,
         "useCell": cellRole != "off", "cellRole": cellRole, "mode": mode, "s26Link": s26Link]
    }

    private var modeHelp: String {
        switch mode {
        case 1: return "Speed: each connection rides one line; connections spread across lines by what each can carry."
        case 3: return "Redundant: everything goes over every line at once; nothing drops, but uses data on every line."
        default: return "Streaming: connections spread across lines, and calls, DNS and handshakes go over every line at once so they never drop."
        }
    }
}
