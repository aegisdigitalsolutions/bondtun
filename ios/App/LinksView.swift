import SwiftUI

/// Every device around, every link to it, and a switch on each: like the
/// Bluetooth menu. Separate from the VPN switch and the profile.
struct LinksSections: View {
    @EnvironmentObject var tunnel: TunnelService
    @EnvironmentObject var store: ConfigStore

    private struct Row: Identifiable {
        let device: String
        let kind: LinkKind
        var found: LenderSnapshot?
        var id: String { LinkPicks.key(device, kind) }
    }

    private struct Device: Identifiable {
        let name: String
        let rows: [Row]
        var id: String { name }
    }

    /// What was found, and what was chosen by hand and isn't here now.
    private var devices: [Device] {
        var rows: [Row] = []
        for l in tunnel.snapshot?.extras?.lenders ?? [] {
            guard let kind = l.link.flatMap(LinkKind.init(rawValue:)) else { continue }
            if !rows.contains(where: { $0.device == l.name && $0.kind == kind }) {
                rows.append(Row(device: l.name, kind: kind, found: l))
            }
        }
        for c in tunnel.linkPicks.chosen where !rows.contains(where: { $0.device == c.device && $0.kind == c.kind }) {
            rows.append(Row(device: c.device, kind: c.kind, found: nil))
        }
        return Dictionary(grouping: rows, by: { $0.device }).sorted { $0.key < $1.key }
            .map { d in Device(name: d.key, rows: d.value.sorted { $0.kind.rawValue > $1.kind.rawValue }) }
    }

    var body: some View {
        if tunnel.isRunning {
            let total = max(tunnel.lines.reduce(0) { $0 + $1.downMbps + $1.upMbps }, 0.001)
            Section {
                if tunnel.lines.isEmpty { Text("Waiting for lines…").foregroundColor(.secondary) }
                ForEach(tunnel.lines) { LineRow(line: $0, share: ($0.downMbps + $0.upMbps) / total) }
                if let lent = tunnel.lent {
                    Label("Lent to other devices: ↓ \(lent.down, specifier: "%.1f")  ↑ \(lent.up, specifier: "%.1f") Mb/s",
                          systemImage: "square.and.arrow.up.on.square").font(.caption.monospacedDigit())
                }
            } header: {
                Text("Now")
            }
        }

        Section {
            Toggle(isOn: Binding(get: { tunnel.linkPicks.auto }, set: { on in
                tunnel.changeLinks { $0.auto = on }
            })) { Label("Use new links by themselves", systemImage: "wand.and.stars") }
        } footer: {
            Text("Off: Bondtun uses only the links you switch on below. Bluetooth always waits for you to switch it on.")
        }

        Section {
            Picker(selection: Binding(get: { tunnel.linkPicks.main ?? "" }, set: { pick in
                change { p in
                    p.main = pick.isEmpty ? nil : pick
                    if p.main == nil || p.backup == p.main { p.backup = nil }
                }
            })) {
                Text("All together").tag("")
                ForEach(lineChoices, id: \.self) { Text(title($0)).tag($0) }
            } label: { Label("Main line", systemImage: "1.circle") }
            if let main = tunnel.linkPicks.main {
                Picker(selection: Binding(get: { tunnel.linkPicks.backup ?? "" }, set: { pick in
                    change { $0.backup = pick.isEmpty ? nil : pick }
                })) {
                    Text("Any other line").tag("")
                    ForEach(lineChoices.filter { $0 != main }, id: \.self) { Text(title($0)).tag($0) }
                } label: { Label("Backup line", systemImage: "2.circle") }
            }
        } header: {
            Text("Main and backup")
        } footer: {
            Text("All together: every line carries traffic, the fastest setup. With a main line, only that one does, and the backup takes over when it fails. With one backup picked, the other lines aren't used. Another device's line also needs its link switched on below. A change reconnects once.")
        }

        if !store.config.lines.borrow || store.config.lines.teamKey.isEmpty {
            Section {
                Label(store.config.lines.teamKey.isEmpty ? "Set a team key under Lines to link devices."
                      : "Turn on \"Use lines my other devices share\" under Lines to link devices.",
                      systemImage: "info.circle").font(.footnote)
            }
        } else if !tunnel.isRunning {
            Section {
                Text("Connect to look for devices. You can still set the links you chose before.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        } else if devices.isEmpty {
            Section {
                HStack {
                    ProgressView()
                    Text("Looking for devices on every link…").font(.footnote).foregroundColor(.secondary)
                }
            }
        }

        ForEach(devices) { d in
            Section(d.name) {
                ForEach(d.rows) { r in
                    Toggle(isOn: Binding(get: { tunnel.linkPicks.uses(r.device, r.kind) }, set: { on in
                        tunnel.changeLinks { $0.set(r.device, r.kind, on, now: Date().timeIntervalSince1970) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(r.kind.title, systemImage: r.kind.icon)
                            Text(detail(r)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { gone in
                    let keys = gone.map { d.rows[$0].id }
                    tunnel.changeLinks { p in keys.forEach { p.choices[$0] = nil } }
                }
            }
        }

        Section {
            Text("""
            1. Turn on Bluetooth sharing on the S26, then connect each device to it in its Bluetooth settings.
            2. Then turn on the hotspots and join them.
            3. Switch the links on here.
            """).font(.footnote)
        } header: {
            Text("Linking devices")
        } footer: {
            Text("The connections themselves are made in the system settings; iOS doesn't let apps make them. A switch here is about this device using the other one's lines. Two links to one device are still one line, so one is used and the other is its backup. With a hotspot's link off, Bondtun uses that Wi-Fi as an ordinary line; turn Wi-Fi off under Lines to stop that too. Bluetooth is slow and can hold back downloads.")
        }
    }

    /// This device's own lines, the devices found, and what is picked but not here.
    private var lineChoices: [String] {
        var all = TransportKind.allCases.map(\.rawValue) + devices.map { LinkPicks.device($0.name) }
        for p in [tunnel.linkPicks.main, tunnel.linkPicks.backup] {
            if let p, !all.contains(p) { all.append(p) }
        }
        return all
    }

    private func title(_ line: String) -> String {
        switch line {
        case TransportKind.wifi.rawValue: return "Wi-Fi"
        case TransportKind.cellular.rawValue: return "Cellular"
        default: return String(line.dropFirst(LinkPicks.device("").count))
        }
    }

    private func change(_ how: (inout LinkPicks) -> Void) {
        tunnel.changeLinks(how)
        tunnel.applyIfRunning(store.config)
    }

    private func detail(_ r: Row) -> String {
        guard let f = r.found else { return "Not here now" }
        if f.refusedKey { return "Has a different team key" }
        if f.lines.isEmpty { return "Here, but shares nothing right now" }
        if !tunnel.linkPicks.uses(r.device, r.kind) { return "Here, not used" }
        if f.linesInUse > 0 { return "In use · \(f.lines.joined(separator: " + "))" }
        return f.backup == true ? "Backup" : "Waiting"
    }
}

private extension LinkKind {
    var title: String {
        switch self {
        case .wifi: return "Over Wi-Fi"
        case .hotspot: return "On this device's hotspot"
        case .other: return "Over Bluetooth or a cable"
        }
    }
    var icon: String {
        switch self {
        case .wifi: return "wifi"
        case .hotspot: return "personalhotspot"
        case .other: return "cable.connector"
        }
    }
}
