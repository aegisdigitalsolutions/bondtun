import SwiftUI
import UIKit

struct LinesView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    @State private var newPeer = ""

    private var lines: Binding<LinesConfig> { $store.config.lines }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: lines.wifi) { Label("Wi-Fi", systemImage: "wifi") }
                    Toggle(isOn: lines.cellular) { Label("Cellular", systemImage: "antenna.radiowaves.left.and.right") }
                    if !store.config.lines.wifi && !store.config.lines.cellular {
                        Label(store.config.lines.borrow && !store.config.lines.teamKey.isEmpty
                              ? "Using only lines your other devices share."
                              : "Turn a line on, or set a team key below to use shared lines.",
                              systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundColor(store.config.lines.borrow && !store.config.lines.teamKey.isEmpty ? .secondary : .btBad)
                    }
                } header: {
                    Text("This device's lines")
                } footer: {
                    Text("Each line you leave on becomes a lane. On the S26 hotspot, this device's Wi-Fi line goes through the S26's own VPN (two tunnels). Turn Wi-Fi off here to use only the lines the S26 shares: one tunnel, still sent from the phone itself. To make a line a backup, set it to backup in Profile → Lines.")
                }

                Section {
                    Toggle(isOn: lines.borrow) {
                        Label("Use lines my other devices share", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    FoundDevices()
                    ForEach(store.config.lines.peers, id: \.self) { p in
                        Label(p, systemImage: "number")
                    }
                    .onDelete { store.config.lines.peers.remove(atOffsets: $0) }
                    HStack {
                        TextField("Add an address, e.g. 192.168.42.1", text: $newPeer)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled(true)
                        Button("Add") {
                            let t = newPeer.trimmingCharacters(in: .whitespaces)
                            if !t.isEmpty && !store.config.lines.peers.contains(t) { store.config.lines.peers.append(t) }
                            newPeer = ""
                        }
                        .disabled(newPeer.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("Borrow lines")
                } footer: {
                    Text("Bondtun looks on your Wi-Fi network for devices that share their lines (the S26 with Bondtun Share, another iPhone with sharing on) and adds each of their lines as an extra lane. Only devices with the same team key are used. Your network below tells it where they are; if one still isn't found, add its address.")
                }

                Section {
                    if tunnel.network.isEmpty {
                        Label(tunnel.networkNote ?? (tunnel.isConnected ? "Signing in to your server…" : "Connect to see your devices."),
                              systemImage: tunnel.networkNote == nil ? "network" : "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundColor(tunnel.networkNote == nil ? .secondary : .btBad)
                    }
                    ForEach(tunnel.network) { d in
                        NetworkDeviceRow(d: d, me: d.id == tunnel.networkSelfID)
                    }
                    if !tunnel.network.isEmpty, let note = tunnel.networkNote {
                        Label("Last hello failed: \(note)", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundColor(.btBad)
                    }
                } header: {
                    Text("Your network")
                } footer: {
                    Text("Every device signed in to your server, wherever it is. Each one reaches the others at its tunnel address. A device borrowing lines finds the sharing ones on any local network the two have in common.")
                }

                Section {
                    Toggle(isOn: lines.share) {
                        Label("Share this device's cellular", systemImage: "square.and.arrow.up.on.square")
                    }
                    if let s = tunnel.snapshot?.extras?.sharing {
                        SharingStatus(s: s)
                    }
                } header: {
                    Text("Share")
                } footer: {
                    Text("Lets your other devices on the same Wi-Fi (like the iPad) use this phone's cellular as one of their lanes, while Bondtun is connected here.")
                }

                Section {
                    HStack {
                        TextField("Team key", text: lines.teamKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .font(.body.monospaced())
                        Button {
                            UIPasteboard.general.string = store.config.lines.teamKey
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless)
                            .disabled(store.config.lines.teamKey.isEmpty)
                    }
                    Button("Make a new team key") {
                        store.config.lines.teamKey = Self.newKey()
                    }
                    TextField("This device's name", text: lines.deviceName)
                } header: {
                    Text("Team")
                } footer: {
                    Text("Use the same team key on every device and in Bondtun Share on the S26. It keeps strangers on the same Wi-Fi from using your lines. The name is what your other devices see.")
                }
            }
            .navigationTitle("Lines")
        }
    }

    static func newKey() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<16).map { _ in chars.randomElement()! })
    }
}

private struct FoundDevices: View {
    @EnvironmentObject var tunnel: TunnelService

    var body: some View {
        let lenders = tunnel.snapshot?.extras?.lenders ?? []
        if !tunnel.isRunning {
            Text("Connect to look for devices.").font(.footnote).foregroundColor(.secondary)
        } else if lenders.isEmpty {
            HStack {
                ProgressView()
                Text("Looking for devices on this Wi-Fi…").font(.footnote).foregroundColor(.secondary)
            }
        }
        ForEach(lenders, id: \.address) { l in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: "iphone.radiowaves.left.and.right").foregroundColor(.btAccent)
                    Text(l.name).font(.body.weight(.medium))
                    Spacer()
                    if l.refusedKey {
                        Pill(text: "Different team key", color: .btBad)
                    } else {
                        Pill(text: "\(l.linesInUse) in use", color: l.linesInUse > 0 ? .btGood : .secondary)
                    }
                }
                Text("\(l.address) · shares \(l.lines.isEmpty ? "nothing right now" : l.lines.joined(separator: " + "))")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct SharingStatus: View {
    let s: SharingSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Pill(text: s.on ? "On" : "Starting", color: s.on ? .btGood : .secondary)
                if s.pausedForCall == true {
                    Pill(text: "Paused for a call", color: .btWarn)
                } else {
                    Pill(text: s.cellularReady ? "Cellular ready" : "No cellular", color: s.cellularReady ? .btGood : .btWarn)
                }
            }
            Text("\(s.devices) device(s) connected · \(s.upBytes / 1_000_000) MB sent · \(s.downBytes / 1_000_000) MB received")
                .font(.caption).foregroundColor(.secondary)
            if s.refusedKeys > 0 {
                Text("Turned away \(s.refusedKeys) request(s) with a different team key.")
                    .font(.caption).foregroundColor(.btWarn)
            }
        }
    }
}

/// One device of the super network.
private struct NetworkDeviceRow: View {
    let d: NetDevice
    let me: Bool

    private var icon: String {
        switch d.platform {
        case "ios": return "iphone"
        case "ipados": return "ipad"
        case "android": return "smartphone"
        default: return "desktopcomputer"
        }
    }

    private var seenText: String {
        if d.online { return "online" }
        if d.seen < 3600 { return "seen \(d.seen / 60) min ago" }
        if d.seen < 86400 { return "seen \(d.seen / 3600) h ago" }
        return "seen \(d.seen / 86400) d ago"
    }

    private var detail: String {
        var parts = ["tunnel \(d.ip)"]
        if !d.lan.isEmpty { parts.append("local " + d.lan.map { "\($0.ip)/\($0.prefix)" }.joined(separator: ", ")) }
        if !d.lines.isEmpty { parts.append("lines " + d.lines.joined(separator: ", ")) }
        if d.sharing { parts.append("sharing its lines") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: icon).foregroundColor(d.online ? .btGood : .secondary)
                Text(d.name + (me ? " · this device" : "")).font(.body.weight(.medium))
                Spacer()
                Text(seenText).font(.caption).foregroundColor(d.online ? .btGood : .secondary)
            }
            Text(detail)
                .font(.caption)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
    }
}
