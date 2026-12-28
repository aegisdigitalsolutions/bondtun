import SwiftUI
import UIKit

/// More → Switches → Open Server.
struct ServerControlView: View {
    @EnvironmentObject var store: ConfigStore
    @ObservedObject private var server = ServerControl.shared
    @AppStorage(ServerControlSwitch.buttons) private var buttonsOn = false
    @AppStorage(ServerControlSwitch.terminal) private var terminalOn = false
    @Environment(\.scenePhase) private var phase
    @State private var editing: ServerRecord?
    @State private var password = ""
    @State private var copied = false
    @State private var confirm: ServerButton?
    @State private var running: ServerButton?
    @State private var terminal = false
    @State private var confirmRemove = false

    var body: some View {
        List {
            if !server.unlocked {
                lockedSection
            } else {
                serverSection
                if server.client != nil {
                    if buttonsOn { statusSection; buttonsSection }
                    if terminalOn { terminalSection }
                    removeSection
                } else if let r = server.current, !r.ready {
                    setupSection(r)
                }
            }
        }
        .navigationTitle("Server")
        .toolbar {
            if server.unlocked { Button("Lock") { server.lock() } }
        }
        .onAppear {
            server.deviceName = store.config.string(K.deviceName).isEmpty ? UIDevice.current.name : store.config.string(K.deviceName)
            server.enter()
            if !server.unlocked { Task { await server.unlock() } }
        }
        .onDisappear { server.leave() }
        .onChange(of: phase) { p in
            if p == .background { server.away() }
            if p == .active { server.back() }
        }
        .navigationDestination(isPresented: $terminal) { ServerOutputScreen(button: nil) }
        .navigationDestination(isPresented: Binding(get: { running != nil }, set: { if !$0 { running = nil } })) {
            ServerOutputScreen(button: running)
        }
        .sheet(item: $editing) { r in
            NavigationStack { ServerEditor(record: r, isNew: !server.servers.contains { $0.id == r.id }) }
        }
        .alert("Is this your server?", isPresented: Binding(get: { server.newcomer != nil }, set: { if !$0 { server.newcomer = nil } }),
               presenting: server.newcomer) { n in
            Button("Trust and connect") { Task { await server.approve(n) } }
            Button("Cancel", role: .cancel) {}
        } message: { n in
            Text("First time here. Its key is\n\(n.fingerprint)\n\nTo be sure, run this on the server in Termius or its web console, and compare:\nfor f in /etc/ssh/ssh_host_*.pub; do ssh-keygen -lf $f; done\n\nFrom then on, a different server is refused.")
        }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { b in
            Button(b.title, role: .destructive) { running = b }
        } message: { b in
            Text(b.confirm)
        }
        .confirmationDialog("Remove this device's access?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await server.removeAccess() } }
        } message: {
            Text("Takes this device's key off the server. Your other devices keep theirs.")
        }
    }

    private var lockedSection: some View {
        Section {
            Button {
                Task { await server.unlock() }
            } label: {
                Label("Unlock", systemImage: "lock.fill")
            }
            .disabled(server.busy != nil)
            if let p = server.problem { Text(p).font(.footnote).foregroundColor(.btBad) }
        } footer: {
            Text("This controls your whole server, so it opens with Face ID, Touch ID or your passcode, and locks itself two minutes after you leave.")
        }
    }

    private var serverSection: some View {
        Section {
            ForEach(server.servers) { r in
                HStack {
                    Button { if r.id != server.current?.id { password = ""; server.select(r.id) } } label: {
                        HStack {
                            Image(systemName: r.id == server.current?.id ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(.btAccent)
                            VStack(alignment: .leading) {
                                Text(r.name).foregroundColor(.primary)
                                Text("\(r.user)@\(r.host)").font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    Spacer()
                    Button { editing = r } label: { Image(systemName: "info.circle") }
                }
                .buttonStyle(.borderless)
            }
            ForEach(suggestions) { r in
                Button { server.add(r) } label: { Label("Add \(r.name)", systemImage: "plus") }
            }
            Button { editing = ServerRecord(name: "", host: "") } label: { Label("Add another server", systemImage: "plus") }
            if let b = server.busy {
                HStack { ProgressView(); Text(b).foregroundColor(.secondary) }
            } else if server.client == nil, server.current?.ready == true {
                Button("Connect") { Task { await server.connect() } }
            }
            if let p = server.problem { Text(p).font(.footnote).foregroundColor(.btBad) }
            if server.changed {
                Button("I replaced this server: forget its old key", role: .destructive) { server.forgetHostKey() }
            }
        } header: {
            Text("Server")
        } footer: {
            if server.client != nil { Text(server.route) }
        }
    }

    /// Your own servers from Location that aren't here yet (countries run on the same one).
    private var suggestions: [ServerRecord] {
        var seen = Set(server.servers.map(\.host))
        return store.config.exits.filter { $0.relayed != true }.compactMap { e in
            guard seen.insert(e.host).inserted else { return nil }
            return ServerRecord(name: e.name, host: e.host)
        }
    }

    private func setupSection(_ r: ServerRecord) -> some View {
        Section {
            SecureField("Password for \(r.user)", text: $password)
                .textContentType(.password)
            Button("Sign in once and add this device") {
                let p = password
                password = ""
                Task { await server.connect(password: p) }
            }
            .disabled(password.isEmpty || server.busy != nil)
            Button(copied ? "Copied" : "Or copy a command for Termius") {
                UIPasteboard.general.string = server.installCommand
                copied = true
            }
            Button("I ran the command: connect") { Task { await server.connect() } }
                .disabled(server.busy != nil)
        } header: {
            Text("Set up, once")
        } footer: {
            Text("This device made its own key. Put it on the server one of two ways: with the server's password, which is used once and not kept, or by running the copied command on the server. After that, no password.")
        }
    }

    private var statusSection: some View {
        Section {
            ForEach(Array(server.rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.title)
                    Spacer()
                    Text(row.value).foregroundColor(color(row.state)).multilineTextAlignment(.trailing)
                }
            }
            Button("Refresh") { Task { await server.refresh() } }
        } header: {
            Text("Status")
        }
    }

    private func color(_ state: String) -> Color {
        switch state {
        case "good": return .btGood
        case "warn": return .btWarn
        case "bad": return .btBad
        default: return .secondary
        }
    }

    private var buttonsSection: some View {
        Section {
            ForEach(ServerButton.all) { b in
                Button {
                    if b.confirm.isEmpty { running = b } else { confirm = b }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(b.title)
                        Text(b.detail).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("Buttons")
        }
    }

    private var terminalSection: some View {
        Section {
            Button { terminal = true } label: { Label("Open the terminal", systemImage: "terminal") }
        } footer: {
            Text("Anything you can type in Termius. It closes when you leave it or iOS puts the app to sleep, and what was running in it stops.")
        }
    }

    private var removeSection: some View {
        Section {
            Button("Remove this device's access", role: .destructive) { confirmRemove = true }
        }
    }
}

/// The terminal, or a button's output.
private struct ServerOutputScreen: View {
    let button: ServerButton?
    @ObservedObject private var server = ServerControl.shared
    @Environment(\.dismiss) private var dismiss
    // held for as long as the screen is open: a reconnect must not run a button again
    @State private var client = ServerControl.shared.client

    var body: some View {
        Group {
            if let client {
                ServerTerminalView(client: client, button: button?.id)
            } else {
                Text("Not connected.").foregroundColor(.secondary)
            }
        }
        .background(Color(red: 0.055, green: 0.067, blue: 0.086))
        .navigationTitle(button?.title ?? server.current?.name ?? "Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { server.enter() }
        .onDisappear {
            server.leave()
            if button != nil { Task { await server.refresh() } }
        }
        .onChange(of: server.unlocked) { on in if !on { dismiss() } }
    }
}

private struct ServerEditor: View {
    @State var record: ServerRecord
    let isNew: Bool
    @State private var port = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $record.name)
                TextField("Address", text: $record.host)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Port", text: $port).keyboardType(.numberPad)
                TextField("Account", text: $record.user)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } footer: {
                Text("SSH's port is 22 unless you changed it. The buttons need root, or an account whose sudo asks for no password.")
            }
            if !isNew {
                Button("Forget this server on this device", role: .destructive) {
                    ServerControl.shared.forget(record.id)
                    dismiss()
                }
            }
        }
        .navigationTitle(isNew ? "Add a server" : record.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { port = String(record.port) }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var r = record
                    r.host = r.host.trimmingCharacters(in: .whitespaces)
                    r.user = r.user.trimmingCharacters(in: .whitespaces)
                    r.port = Int(port) ?? 22
                    if r.name.isEmpty { r.name = r.host }
                    if isNew { ServerControl.shared.add(r) } else { ServerControl.shared.update(r) }
                    dismiss()
                }
                .disabled(record.host.trimmingCharacters(in: .whitespaces).isEmpty || record.user.isEmpty
                          || !(1...65535).contains(Int(port) ?? 0))
            }
        }
    }
}
