import SwiftUI

struct ContentView: View {
    @StateObject private var tm = TunnelManager()

    @AppStorage("server") private var server = ""
    @AppStorage("psk") private var psk = ""
    @AppStorage("tunIP") private var tunIP = "10.77.0.2"
    @AppStorage("s26") private var s26 = "auto"
    @AppStorage("useCell") private var useCell = true
    @AppStorage("profile") private var profile = "speed"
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

                Section(header: Text("Profile"),
                        footer: Text(profileHelp + "\n\nSwitching profile reconnects in about a second.")) {
                    Picker("Profile", selection: $profile) {
                        Text("Speed").tag("speed")
                        Text("SIP").tag("sip")
                        Text("Money").tag("money")
                        Text("Security").tag("security")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: profile) { _ in
                        if tm.status == .connected || tm.status == .connecting || tm.status == .reasserting {
                            Task { await tm.saveAndConnect(config: currentConfig) }
                        }
                    }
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

    /// What each profile does to the bond (engine modes: 1 speed, 2 streaming, 4 lanes).
    private var currentConfig: [String: Any] {
        var mode = 4
        var excludeApple = false
        var killSwitch = false
        switch profile {
        case "sip": mode = 2
        case "money": mode = 1; excludeApple = true
        case "security": mode = 4; killSwitch = true
        default: mode = 4
        }
        return ["server": server, "psk": psk, "tunIP": tunIP, "s26": s26,
                "useCell": cellRole != "off", "cellRole": cellRole, "mode": mode, "s26Link": s26Link,
                "profile": profile, "excludeApple": excludeApple, "killSwitch": killSwitch]
    }

    private var profileHelp: String {
        switch profile {
        case "sip": return "SIP: every call packet goes over every line at once, and each other connection stays on one line, so calls get the lowest jitter."
        case "money": return "Money: each connection stays on one line, so your address never changes mid-session. Apple traffic (Apple Pay, Wallet, iCloud) skips the Linode."
        case "security": return "Security: every line as its own lane, plus a kill switch. If the tunnel drops, nothing leaks out around it."
        default: return "Speed: every line is its own lane. Big downloads and uploads are spread over all lanes at once; calls ride the two best lanes."
        }
    }
}
