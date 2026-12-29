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
        /// It was told not to lend to this one.
        var refusesUs: Bool { rows.contains { $0.found?.refusesUs == true } }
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
        // and those that only pull from this one, or have a direction set
        let links = Dictionary(grouping: rows, by: { $0.device })
        let names = Set(links.keys).union(tunnel.borrowers.keys).union(tunnel.linkPicks.directions.keys).subtracting([""])
        return names.sorted().map { n in
            Device(name: n, rows: (links[n] ?? []).sorted { $0.kind.rawValue > $1.kind.rawValue })
        }
    }

    /// Lines over Wi-Fi Aware: what this device does on those links, and how it goes.
    private var aware: some View {
        Section {
            Picker(selection: Binding(get: { store.config.string(K.awareLines) }, set: { pick in
                store.config.set(K.awareLines, pick == "off" ? nil : pick)
            })) {
                Text("Off").tag("off")
                Text("Answers").tag(AwareRole.answer.rawValue)
                Text("Connects").tag(AwareRole.connect.rawValue)
            } label: { Label("Wi-Fi Aware", systemImage: "dot.radiowaves.left.and.right") }
            if let report = tunnel.snapshot?.extras?.aware {
                Text(report.events.suffix(6).joined(separator: "\n")).font(.caption.monospaced())
                Button("Copy") { UIPasteboard.general.string = report.text() }
            }
        } header: {
            Text("Straight to each other")
        } footer: {
            Text("New, and not proven yet. Links iPhones and iPads with no hotspot and no router. Pair them first: More → Switches → Wi-Fi Aware test. Then set one device to Answers and the others to Connects; two set the same don't link. Uses more battery. A change reconnects once.")
        }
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

        directionSwitches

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

        if tunnel.linkPicks.main == nil { priorities }

        if store.config.lines.teamKey.isEmpty {
            Section {
                Label("Set a team key under Lines to link devices.", systemImage: "info.circle").font(.footnote)
            }
        } else if !store.config.lines.borrow {
            Section {
                Label("Turn on \"Pull from my other devices\" above to find devices.", systemImage: "info.circle").font(.footnote)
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

        ForEach(devices) { device($0) }

        if #available(iOS 26.0, *) { aware }

        Section {
            Text("""
            1. Turn on Bluetooth sharing on the S26, then connect each device to it in its Bluetooth settings.
            2. Then turn on the hotspots and join them.
            3. Switch the links on here.
            """).font(.footnote)
        } header: {
            Text("Linking devices")
        } footer: {
            Text("The connections themselves are made in the system settings; iOS doesn't let apps make them. The direction works from this device alone: it stops pulling, and it turns the other one away. Turning one away needs this version of Bondtun on both, and goes by the device's name, so give each its own. A switch on a link is about this device pulling over it. Two links to one device are still one line, so one is used and the other is its backup. With a hotspot's link off, Bondtun uses that Wi-Fi as an ordinary line; turn Wi-Fi off under Lines to stop that too. Bluetooth is slow and can hold back downloads.")
        }
    }

    private var directionSwitches: some View {
        Section {
            Toggle(isOn: $store.config.lines.borrow) {
                Label("Pull from my other devices", systemImage: "square.and.arrow.down")
            }
            Toggle(isOn: $store.config.lines.share) {
                Label("Lend this device's cellular", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Direction")
        } footer: {
            Text("The two main switches, the same as under Lines; a change reconnects once. Set the direction for each device below.")
        }
    }

    private var priorities: some View {
        Section {
            ForEach(lineChoices, id: \.self) { line in
                Picker(selection: Binding(get: { tunnel.linkPicks.priority(line) }, set: { level in
                    tunnel.changeLinks { $0.set(line, priority: level) }
                })) {
                    Text("Use first").tag(1)
                    Text("Normal").tag(0)
                    Text("Use last").tag(-1)
                } label: { Text(title(line)) }
            }
            if !store.config.string(K.scheduler).hasPrefix("wlb") {
                Label("Not used now: priority needs scheduler wlb or wlb-udp-pin in the profile.", systemImage: "info.circle")
                    .font(.footnote).foregroundColor(.btWarn)
            }
        } header: {
            Text("Priority")
        } footer: {
            Text("Which line gets pulled from more, for downloads and uploads. A line on Use first is filled before the others, and what doesn't fit goes on to the next. All on Normal: Bondtun spreads by speed. No reconnect. Each device sets its own. Bluetooth keeps to its own job, and so does the line for calls.")
        }
    }

    private func device(_ d: Device) -> some View {
        let way = tunnel.linkPicks.direction(d.name)
        return Section {
            Picker(selection: Binding(get: { way }, set: { new in
                tunnel.changeLinks { $0.set(d.name, new) }
            })) {
                Text("Both ways").tag(LinkPicks.Direction.both)
                Text("Only pull from \(d.name)").tag(LinkPicks.Direction.pull)
                Text("Only lend to \(d.name)").tag(LinkPicks.Direction.lend)
                Text("Neither").tag(LinkPicks.Direction.off)
            } label: { Label("Direction", systemImage: "arrow.left.arrow.right") }
            VStack(alignment: .leading, spacing: 4) {
                Label(pulling(d, way), systemImage: "arrow.down.to.line")
                Label(lending(d, way), systemImage: "arrow.up.to.line")
            }
            .font(.caption.monospacedDigit()).foregroundColor(.secondary)
            ForEach(d.rows) { linkSwitch($0, pulls: way.pulls) }
            .onDelete { gone in
                let keys = gone.map { d.rows[$0].id }
                tunnel.changeLinks { p in keys.forEach { p.choices[$0] = nil } }
            }
        } header: {
            Text(d.name)
        }
    }

    private func linkSwitch(_ r: Row, pulls: Bool) -> some View {
        Toggle(isOn: Binding(get: { tunnel.linkPicks.isOn(r.device, r.kind) }, set: { on in
            tunnel.changeLinks { $0.set(r.device, r.kind, on, now: Date().timeIntervalSince1970) }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Label(r.kind.title, systemImage: r.kind.icon)
                Text(detail(r)).font(.caption).foregroundColor(.secondary)
            }
        }
        .disabled(!pulls)
    }

    /// This device's own lines, the devices found, and what is picked but not here.
    private var lineChoices: [String] {
        var all = TransportKind.allCases.map(\.rawValue) + devices.filter { !$0.rows.isEmpty }.map { LinkPicks.device($0.name) }
        for p in [tunnel.linkPicks.main, tunnel.linkPicks.backup] + tunnel.linkPicks.priorities.keys.sorted() {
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

    /// What this device pulls from the other one, now.
    private func pulling(_ d: Device, _ way: LinkPicks.Direction) -> String {
        if !way.pulls { return "This device doesn't pull from \(d.name)" }
        if !store.config.lines.borrow { return "This device pulls from nobody: its switch is off" }
        if d.refusesUs { return "\(d.name) is set not to lend to this device" }
        let label = LinkPicks.pathLabel(d.name)
        guard let l = tunnel.lines.first(where: { $0.kind == "shared" && $0.name == label }) else {
            return "This device pulls nothing from \(d.name) now"
        }
        return "This device pulls from \(d.name): " + rates(l.downMbps, l.upMbps)
    }

    /// And what the other one pulls from this device.
    private func lending(_ d: Device, _ way: LinkPicks.Direction) -> String {
        if !way.lends { return "\(d.name) can't pull from this device" }
        if !store.config.lines.share { return "This device lends to nobody: its switch is off" }
        guard let b = tunnel.borrowers[d.name] else { return "\(d.name) pulls nothing from this device now" }
        return "\(d.name) pulls from this device: " + rates(b.down, b.up)
    }

    private func rates(_ down: Double, _ up: Double) -> String {
        String(format: "↓ %.1f  ↑ %.1f Mb/s", down, up)
    }

    private func detail(_ r: Row) -> String {
        guard let f = r.found else { return "Not here now" }
        if f.refusedKey { return "Has a different team key" }
        if f.refusesUs == true { return "Here, but set not to lend to this device" }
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
        case .aware: return "Directly, over Wi-Fi Aware"
        }
    }
    var icon: String {
        switch self {
        case .wifi: return "wifi"
        case .hotspot: return "personalhotspot"
        case .other: return "cable.connector"
        case .aware: return "dot.radiowaves.left.and.right"
        }
    }
}
