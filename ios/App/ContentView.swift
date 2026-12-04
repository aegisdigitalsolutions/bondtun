import SwiftUI

// MARK: - Shared settings

enum Profiles {
    static let all = ["speed", "sip", "money", "security"]

    static func title(_ p: String) -> String {
        switch p {
        case "sip": return "SIP"
        case "money": return "Money"
        case "security": return "Security"
        default: return "Speed"
        }
    }

    static func help(_ p: String) -> String {
        switch p {
        case "sip": return "Calls are copied onto every line at once; every other connection stays on one line. Lowest jitter."
        case "money": return "Each connection stays on one line, so your address never changes mid-session. Apple Pay, Wallet and iCloud skip the exit server."
        case "security": return "Every line as its own lane, plus a kill switch: if the tunnel drops, nothing leaks around it."
        default: return "Every line is its own lane. Big downloads and uploads spread across all lanes; calls ride the two best."
        }
    }
}

/// Reads the bits of the text config the app itself needs (the tunnel parses
/// the whole thing with the Go engine and reports any mistakes).
enum ConfigText {
    static func template(server: String, key: String) -> String {
        """
        # Bondtun config. Edit freely; Save & Connect checks it.

        [General]
        profile = speed          # speed | sip | money | security
        exit = miami             # which [Exit] below to use
        # kill-switch = true     # force on/off (Security turns it on)
        # apple-direct = true    # Apple Pay/Wallet/iCloud skip the exit (Money turns it on)

        [Exit]
        # name = ip:port, key    (one line per exit server / location)
        miami = \(server.isEmpty ? "104.64.96.147:4443" : server), \(key.isEmpty ? "PASTE-KEY-HERE" : key)

        [Rule]
        # TYPE,VALUE,ACTION — first match wins.
        # Types: DOMAIN, DOMAIN-SUFFIX, DOMAIN-KEYWORD, IP-CIDR, DST-PORT, FINAL
        # Actions: SPEED (all lanes), SIP (copied on every lane),
        #          MONEY (one lane, steady), PROFILE (profile default),
        #          DIRECT (skip the exit; IP-CIDR only)
        DST-PORT,5060-5061,SIP
        DOMAIN-KEYWORD,voip,SIP
        DOMAIN-SUFFIX,chase.com,MONEY
        DOMAIN-SUFFIX,bankofamerica.com,MONEY
        DOMAIN-SUFFIX,wellsfargo.com,MONEY
        DOMAIN-SUFFIX,paypal.com,MONEY
        DOMAIN-SUFFIX,cash.app,MONEY
        DOMAIN-SUFFIX,venmo.com,MONEY
        DOMAIN,speed.cloudflare.com,SPEED
        FINAL,PROFILE
        """
    }

    private static func section(_ text: String, _ name: String) -> [String] {
        var out: [String] = []
        var inside = false
        for raw in text.components(separatedBy: .newlines) {
            var line = raw
            if let i = line.firstIndex(of: "#") { line = String(line[..<i]) }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inside = line.dropFirst().dropLast().lowercased() == name
                continue
            }
            if inside { out.append(line) }
        }
        return out
    }

    static func exits(_ text: String) -> [String] {
        section(text, "exit").compactMap { line in
            line.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    static func general(_ text: String, _ key: String) -> String? {
        for line in section(text, "general") {
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2 && kv[0].lowercased() == key { return kv[1] }
        }
        return nil
    }

    static func killSwitch(_ text: String, profile: String) -> Bool {
        if let v = general(text, "kill-switch")?.lowercased() { return v == "true" }
        return profile == "security"
    }
}

// MARK: - Root

struct ContentView: View {
    @StateObject private var tm = TunnelManager()

    // legacy single-server fields, used once to seed the config
    @AppStorage("server") private var server = ""
    @AppStorage("psk") private var psk = ""

    @AppStorage("configText") private var configText = ""
    @AppStorage("profile") private var profile = "speed"
    @AppStorage("exit") private var exit = ""
    @AppStorage("tunIP") private var tunIP = "10.77.0.2"
    @AppStorage("s26") private var s26 = "auto"
    @AppStorage("cellRole") private var cellRole = "bond"
    @AppStorage("s26Link") private var s26Link = "proxy"

    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        TabView {
            HomeView(tm: tm, profile: $profile, exit: $exit, configText: configText, connect: connect)
                .tabItem { Label("Home", systemImage: "bolt.horizontal.circle") }
            RulesView(configText: $configText, isActive: tm.isActive, apply: connect,
                      resetTemplate: { configText = ConfigText.template(server: server, key: psk) })
                .tabItem { Label("Config", systemImage: "doc.text") }
            LinesView(s26: $s26, s26Link: $s26Link, cellRole: $cellRole, tunIP: $tunIP)
                .tabItem { Label("Lines", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .onAppear {
            if configText.isEmpty {
                configText = ConfigText.template(server: server, key: psk)
            }
            if profile.isEmpty { profile = "speed" }
        }
        .onReceive(tick) { _ in tm.refreshStats() }
    }

    private var currentConfig: [String: Any] {
        ["configText": configText, "profile": profile, "exit": exit, "tunIP": tunIP,
         "s26": s26, "s26Link": s26Link, "cellRole": cellRole,
         "useCell": cellRole != "off"]
    }

    private func connect() {
        let ks = ConfigText.killSwitch(configText, profile: profile)
        Task { await tm.saveAndConnect(config: currentConfig, killSwitch: ks) }
    }
}

// MARK: - Home: connect, profile, location, live lanes

struct HomeView: View {
    @ObservedObject var tm: TunnelManager
    @Binding var profile: String
    @Binding var exit: String
    let configText: String
    let connect: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Circle()
                            .fill(tm.status == .connected ? Color.green : (tm.isActive ? Color.orange : Color.gray))
                            .frame(width: 12, height: 12)
                        Text(tm.status.label).font(.headline)
                        Spacer()
                        if let s = tm.stats {
                            Text("\(s.mode) · \(s.connections) conn")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    if tm.isActive {
                        Button("Disconnect", role: .destructive) { tm.disconnect() }
                    } else {
                        Button("Connect") { connect() }.font(.headline)
                    }
                    if !tm.lastError.isEmpty {
                        Text(tm.lastError).foregroundColor(.red).font(.footnote)
                    }
                }

                Section(header: Text("Profile"), footer: Text(Profiles.help(profile))) {
                    Picker("Profile", selection: $profile) {
                        ForEach(Profiles.all, id: \.self) { Text(Profiles.title($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: profile) { _ in if tm.isActive { connect() } }
                }

                Section(header: Text("Location"),
                        footer: Text("Exits come from [Exit] in Config. Add a server there to add a location.")) {
                    let names = ConfigText.exits(configText)
                    Picker("Exit", selection: $exit) {
                        Text("Config default").tag("")
                        ForEach(names, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .onChange(of: exit) { _ in if tm.isActive { connect() } }
                }

                if let s = tm.stats {
                    let lanes = s.lanes ?? []
                    Section(header: Text("Totals")) {
                        HStack {
                            Metric(title: "Down", value: String(format: "%.1f", lanes.reduce(0) { $0 + $1.downMbps }), unit: "Mb/s")
                            Metric(title: "Up", value: String(format: "%.1f", lanes.reduce(0) { $0 + $1.upMbps }), unit: "Mb/s")
                            Metric(title: "Lanes up", value: "\(lanes.filter { $0.up }.count)/\(lanes.count)", unit: "")
                        }
                    }
                    Section(header: Text("Lanes")) {
                        ForEach(lanes) { LaneRow(lane: $0) }
                        ForEach((s.errors ?? [:]).sorted(by: { $0.key < $1.key }), id: \.key) { item in
                            Text("\(item.key): \(item.value)").font(.caption).foregroundColor(.red)
                        }
                    }
                }
            }
            .navigationTitle("Bondtun")
        }
    }
}

struct Metric: View {
    let title: String
    let value: String
    let unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.title3.monospacedDigit().bold())
                Text(unit).font(.caption2).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LaneRow: View {
    let lane: LaneStat
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(lane.up ? Color.green : Color.red).frame(width: 8, height: 8)
                Text(lane.name).font(.headline)
                if lane.role == "backup" {
                    Text("backup").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.2)).clipShape(Capsule())
                }
                Spacer()
                Text("\(lane.rttMs) ms").font(.caption.monospacedDigit())
                Text(String(format: "%.1f%% loss", lane.loss))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(lane.loss > 5 ? .red : (lane.loss > 1 ? .orange : .secondary))
            }
            ProgressView(value: min(max(lane.share, 0), 100), total: 100)
                .tint(lane.up ? .blue : .gray)
            HStack {
                Text(String(format: "↓ %.1f  ↑ %.1f Mb/s", lane.downMbps, lane.upMbps))
                Spacer()
                Text(String(format: "share %.0f%%", lane.share) + "  ·  \(lane.downMB)/\(lane.upMB) MB")
            }
            .font(.caption2.monospacedDigit())
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Config editor

struct RulesView: View {
    @Binding var configText: String
    let isActive: Bool
    let apply: () -> Void
    let resetTemplate: () -> Void
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $configText)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 8)
                Text("Rules pick how each connection is carried. A mistake shows up on Home with its line number when you connect.")
                    .font(.caption2).foregroundColor(.secondary).padding(8)
            }
            .navigationTitle("Config")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Template") { confirmReset = true }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(isActive ? "Apply" : "Save & Connect") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        apply()
                    }
                }
            }
            .confirmationDialog("Replace your config with the template?", isPresented: $confirmReset) {
                Button("Replace", role: .destructive) { resetTemplate() }
            }
        }
    }
}

// MARK: - Lines

struct LinesView: View {
    @Binding var s26: String
    @Binding var s26Link: String
    @Binding var cellRole: String
    @Binding var tunIP: String

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("S26"),
                        footer: Text("\"auto\" finds the hotspot by itself. Relay app = the Bondtun Relay on the S26 (its T-Mobile line and its Wi-Fi, e.g. the AT&T box, become two lanes). sing-box proxy = through sing-box's local proxy. \"off\" = plain Wi-Fi.")) {
                    TextField("auto / IP / off", text: $s26)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Picker("Link", selection: $s26Link) {
                        Text("Relay app").tag("relay")
                        Text("sing-box proxy").tag("proxy")
                    }
                }
                Section(header: Text("This iPhone's cellular")) {
                    Picker("Role", selection: $cellRole) {
                        Text("Lane").tag("bond")
                        Text("Backup").tag("backup")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.segmented)
                }
                Section(header: Text("Tunnel"), footer: Text("One address per device: 10.77.0.2, .3, .4…")) {
                    TextField("Tunnel address", text: $tunIP)
                        .keyboardType(.decimalPad)
                }
                Section(footer: Text("Changes here apply on the next Connect.")) { EmptyView() }
            }
            .navigationTitle("Lines")
        }
    }
}
