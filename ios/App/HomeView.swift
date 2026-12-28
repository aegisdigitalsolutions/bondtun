import SwiftUI

struct HomeView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        NavigationStack {
            List {
                PowerSection()
                if store.config.currentExit == nil {
                    FirstRunSection()
                }
                ProfileSection()
                LocationSection()
                if tunnel.isRunning {
                    LiveSection()
                }
                PendingChangesSection()
                TestModeBanner()
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Bondtun")
        }
    }
}

private struct PowerSection: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService

    private var faxe: Bool { store.config.string(K.mode).lowercased() == "faxe-tun" }

    private var modeNote: String {
        guard faxe else { return "Bond Tun: packets inside the tunnel are line-sized, as before." }
        if store.config.currentExit?.relayed == true {
            return "Faxe Tun: this location goes through your server, so it runs as Bond Tun here."
        }
        let size = min(store.config.int(K.faxeMTU) ?? EngineTuning.iPhoneFaxeMTU, EngineTuning.iPhoneFaxeMTU)
        return "Faxe Tun: TCP moves in packets up to \(size) inside the tunnel, so the phone does less work. Turns the TCP lane on."
    }

    var body: some View {
        Section {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(tunnel.isConnected ? Color.btGood : Color.secondary.opacity(0.25))
                        .frame(width: 46, height: 46)
                    Image(systemName: "power")
                        .font(.title3.weight(.bold))
                        .foregroundColor(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(tunnel.stateText).font(.headline)
                    if let exit = store.config.currentExit {
                        Text("\(store.activeName) · \(exit.flag) \(exit.name)")
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                }
                Spacer()
                if tunnel.busy {
                    ProgressView()
                } else {
                    Toggle("", isOn: Binding(
                        get: { tunnel.isRunning },
                        set: { on in
                            if on { Task { await tunnel.connect(store.config) } } else { tunnel.disconnect() }
                        }))
                        .labelsHidden()
                        .disabled(store.config.currentExit == nil)
                }
            }
            .padding(.vertical, 6)
            Toggle("Stay connected", isOn: Binding(
                get: { store.config.bool(K.onDemand) },
                set: { store.config.set(K.onDemand, $0 ? "true" : "false") }))
            Text("iOS brings Bondtun back by itself after a drop, a restart or an app update. To turn Bondtun off, use the switch above: turned off in iOS Settings, it comes straight back.")
                .font(.footnote)
                .foregroundColor(.secondary)
            // Bond Tun / Faxe Tun: changes apply on their own while connected.
            Picker("Mode", selection: Binding(
                get: { faxe },
                set: { store.config.set(K.mode, $0 ? "faxe-tun" : nil) })) {
                Text("Bond Tun").tag(false)
                Text("Faxe Tun").tag(true)
            }
            .pickerStyle(.segmented)
            Text(modeNote)
                .font(.footnote)
                .foregroundColor(.secondary)
            if let backup = tunnel.snapshot?.extras?.onBackup {
                Label("On your backup server, \(backup): \(store.config.currentExit?.name ?? "your server") didn't answer.",
                      systemImage: "arrow.triangle.branch")
                    .font(.footnote)
                    .foregroundColor(.btWarn)
                Button("Go back to \(store.config.currentExit?.name ?? "your server")") {
                    Task { await tunnel.connect(store.config) }
                }
                .disabled(tunnel.busy)
            }
            if let p = tunnel.snapshot?.extras?.startProblem {
                Label("Not in the tunnel, trying every half minute: " + TunnelService.explain(p),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundColor(.btWarn)
            }
            if let err = tunnel.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundColor(.btBad)
            }
        }
    }
}

private struct FirstRunSection: View {
    var body: some View {
        Section {
            NavigationLink {
                LocationsView()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Add your exit server", systemImage: "server.rack").font(.headline)
                    Hint("Paste the link your server prints (mqvpn://…). On the server run:  mqvpn-server-info")
                }
                .padding(.vertical, 4)
            }
        }
    }
}

private struct ProfileSection: View {
    @EnvironmentObject var store: ConfigStore

    var body: some View {
        let problems = store.diagnostics.filter(\.isError).count
        Section {
            Menu {
                ForEach(store.profiles) { p in
                    Button {
                        store.open(p.name)
                    } label: {
                        if p.name == store.activeName {
                            Label(p.name, systemImage: "checkmark")
                        } else {
                            Text(p.name)
                        }
                    }
                }
            } label: {
                HStack {
                    Label(store.activeName, systemImage: "slider.horizontal.3")
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").foregroundColor(.secondary)
                }
            }
            if problems > 0 {
                Label("\(problems) line\(problems == 1 ? "" : "s") in this profile can't be used: see Profile.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundColor(.btWarn)
            }
        } header: {
            Text("Profile")
        } footer: {
            Text("Switching profiles applies right away while connected. Edit them in the Profile tab.")
        }
    }
}

private struct LocationSection: View {
    @EnvironmentObject var store: ConfigStore

    var body: some View {
        Section("Location") {
            NavigationLink {
                LocationsView()
            } label: {
                HStack {
                    if let e = store.config.currentExit {
                        Text(e.flag).font(.title2)
                        VStack(alignment: .leading) {
                            Text(e.name).font(.body.weight(.medium))
                            Text(e.address).font(.caption).foregroundColor(.secondary)
                        }
                    } else {
                        Text("No location yet").foregroundColor(.secondary)
                    }
                    Spacer()
                    Text("\(store.config.exits.count) saved").font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }
}

private struct LiveSection: View {
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        let total = max(tunnel.totalDownMbps + tunnel.totalUpMbps, 0.0001)
        Section {
            HStack {
                Stat(title: "Download", value: String(format: "%.1f", tunnel.totalDownMbps), unit: "Mb/s")
                Stat(title: "Upload", value: String(format: "%.1f", tunnel.totalUpMbps), unit: "Mb/s")
                Stat(title: "Lines", value: "\(tunnel.lines.filter(\.inUse).count)/\(tunnel.lines.count)", unit: "active")
            }
            .padding(.vertical, 4)
            if tunnel.lines.isEmpty {
                Text("Waiting for lines…").foregroundColor(.secondary)
            }
            ForEach(tunnel.lines) { line in
                LineRow(line: line, share: (line.downMbps + line.upMbps) / total)
            }
        } header: {
            Text("Live")
        } footer: {
            LiveFooter()
        }
    }
}

private struct LiveFooter: View {
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        let x = tunnel.snapshot?.extras
        var parts: [String] = []
        if let s = tunnel.snapshot?.stats {
            parts.append(String(format: "Delay %.0f ms", s.srttMs))
            // Last 10 s, like the S26 app; the since-start total next to it
            // (the engine's own count, which only ever adds up).
            if let recent = tunnel.recentLossPct {
                var text = String(format: "loss %.1f%% now", recent)
                if let total = tunnel.totalLossPct { text += String(format: " (%.1f%% since start)", total) }
                parts.append(text)
            } else if s.dgramSent > 0 {
                parts.append(String(format: "loss %.1f%% since start", 100 * Double(s.dgramLost) / Double(s.dgramSent)))
            }
        }
        if let x, x.directRoutes > 0 { parts.append("\(x.directRoutes) direct routes") }
        if let x, x.blockedPackets > 0 { parts.append("\(x.blockedPackets) packets blocked") }
        if let note = x?.resolveNote { parts.append(note) }
        if let mb = x?.memoryMB {
            let peak = x?.memoryPeakMB ?? mb
            var text = String(format: peak >= mb + 1 ? "memory %.0f MB (peak %.0f)" : "memory %.0f MB", mb, peak)
            if let limit = x?.memoryLimitMB { text += String(format: " of %.0f", limit) }
            parts.append(text)
        }
        if let n = x?.guardPauses, n > 0 { parts.append("guard waits \(n)") }
        if let b = x?.uploadBudgetMbps {
            parts.append(String(format: "upload budget %.1f Mbps (got through %.1f)", b, x?.uploadConfirmedMbps ?? 0))
        }
        return Text(parts.joined(separator: " · "))
    }
}

private struct PendingChangesSection: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        if tunnel.applying {
            Section {
                Label("Applying your changes…", systemImage: "arrow.clockwise")
                    .foregroundColor(.secondary)
            }
        } else if tunnel.isConnected, tunnel.isStale(store.config) {
            Section {
                Button {
                    Task { await tunnel.connect(store.config) }
                } label: {
                    Label("Apply changes now (reconnects for a second)", systemImage: "arrow.clockwise")
                }
            } footer: {
                Text("Your changes apply on their own in a moment. Tap to apply them right away.")
            }
        }
    }
}
