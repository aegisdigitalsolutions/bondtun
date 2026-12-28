import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocationsView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    @State private var editing: Exit?
    @State private var adding = false
    @State private var pasteError: String?
    @State private var pasteNote: String?
    // Countries (VPN provider)
    @State private var providerStatus: ServerAgent.Status?
    @State private var signingIn = false
    @State private var confirmSignOut = false
    @State private var providerWorking = false
    @State private var providerNote: String?

    var body: some View {
        List {
            Section {
                ForEach(store.config.exits) { exit in
                    ExitRow(exit: exit, active: exit.id == store.config.currentExit?.id) {
                        select(exit)
                    } edit: {
                        editing = exit
                    }
                }
                .onDelete { idx in
                    // the profile then uses its first location (or the one [General] location names)
                    store.config.exits.remove(atOffsets: idx)
                }
                .onMove { from, to in store.config.exits.move(fromOffsets: from, toOffset: to) }
                if store.config.exits.isEmpty {
                    Text("No locations yet").foregroundColor(.secondary)
                }
            } header: {
                Text("Exit servers")
            } footer: {
                Text("Your traffic leaves the internet from the location you pick, so websites see that server's address. Tap one to use it. Locations are part of the profile in use ([Location]).")
            }

            backupSection

            countriesSection

            Section {
                Button {
                    pasteLink()
                } label: {
                    Label("Paste server link", systemImage: "doc.on.clipboard")
                }
                Button {
                    adding = true
                } label: {
                    Label("Add by hand", systemImage: "plus")
                }
                if let pasteError {
                    Text(pasteError).font(.footnote).foregroundColor(.btBad)
                }
                if let pasteNote {
                    Text(pasteNote).font(.footnote).foregroundColor(.secondary)
                }
            } header: {
                Text("Add a location")
            } footer: {
                Text("On your server (Termius), run  mqvpn-server-info  and copy the mqvpn:// link it prints. For countries, run the Bondtun locations script on the server and paste the whole block of links it prints: every country is added at once.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Location")
        .toolbar { EditButton() }
        .sheet(item: $editing) { exit in
            NavigationStack {
                ExitEditor(original: exit) { saved in
                    store.config.update(saved)
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                ExitEditor(original: nil) { saved in
                    store.config.upsert(saved)
                }
            }
        }
        .sheet(isPresented: $signingIn) {
            NavigationStack {
                ProviderSignInSheet(agent: agent) { message in
                    providerNote = message
                    Task { await refreshProvider() }
                }
            }
        }
        .confirmationDialog("Sign out of \(providerStatus?.provider?.name ?? "the provider")?",
                            isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out and remove its countries", role: .destructive) { Task { await signOut() } }
        }
        .task(id: agent?.host) { await refreshProvider() }
    }

    // MARK: Backup server

    @ViewBuilder private var backupSection: some View {
        let choices = store.config.backupChoices
        if !choices.isEmpty {
            Section {
                Picker("Backup server", selection: Binding(
                    get: { store.config.backupExit?.name ?? "" },
                    set: { store.config.set(K.backupLocation, $0.isEmpty ? nil : $0) })) {
                    Text("None").tag("")
                    ForEach(choices) { Text("\($0.flag) \($0.name)").tag($0.name) }
                }
                if let b = store.config.backupExit {
                    Button("Switch to \(b.name) now") {
                        store.config.useBackup()
                        if tunnel.isRunning { Task { await tunnel.connect(store.config) } }
                    }
                    .disabled(tunnel.busy)
                }
            } header: {
                Text("Backup server")
            } footer: {
                Text("Switching cuts calls and downloads for a moment. The server you leave becomes the backup, so the same button takes you back. To have Bondtun switch by itself when your server is down, turn that on in More → Switches.")
            }
        }
    }

    // MARK: Countries through a VPN provider

    /// bondtun-agent on your server: reachable only through the tunnel, and
    /// only from your direct location (signing in restarts the countries).
    private var agent: ServerAgent? {
        guard tunnel.isRunning, let exit = store.config.currentExit, exit.relayed != true,
              tunnel.snapshot?.extras?.onBackup == nil,
              let ip = tunnel.snapshot?.tunnel?.assignedIp,
              let gw = ServerAgent.gateway(forAssigned: ip) else { return nil }
        return ServerAgent(host: gw, key: exit.key)
    }

    @ViewBuilder private var countriesSection: some View {
        Section {
            if let p = providerStatus?.provider {
                HStack {
                    Label(p.name, systemImage: "person.badge.key")
                    Spacer()
                    Text("\(providerStatus?.locations.count ?? 0) countries").foregroundColor(.secondary)
                }
                Button("Add its countries to this profile") {
                    if let st = providerStatus { providerNote = "\(Countries.add(st, to: store)) countries in Location." }
                }
                Button("Sign out of \(p.name)", role: .destructive) { confirmSignOut = true }
                    .disabled(agent == nil || providerWorking)
            }
            Button {
                signingIn = true
            } label: {
                Label(providerStatus?.provider == nil ? "Sign in to a VPN provider" : "Change provider",
                      systemImage: "key")
            }
            .disabled(agent == nil || providerWorking)
            if providerWorking { ProgressView() }
            if let providerNote { Text(providerNote).font(.footnote).foregroundColor(.secondary) }
        } header: {
            Text("Countries")
        } footer: {
            if !tunnel.isRunning {
                Text("Connect first: your phone reaches your server's agent through the tunnel.")
            } else if store.config.currentExit?.relayed == true {
                Text("Switch to your direct location (not a country) to sign in or out.")
            } else {
                Text("Your phones keep bonding to your server; the server carries the traffic on through the provider in the country you pick.")
            }
        }
    }

    private func refreshProvider() async {
        guard let agent else { return }
        providerStatus = try? await agent.status()
    }

    private func signOut() async {
        guard let agent, let base = store.config.currentExit else { return }
        providerWorking = true
        defer { providerWorking = false }
        do {
            try await agent.signOut()
            store.config.exits.removeAll { $0.host == base.host && $0.relayed == true }
            providerStatus = nil
            providerNote = "Signed out; its countries were removed."
        } catch {
            providerNote = error.localizedDescription
        }
    }

    private func select(_ exit: Exit) {
        guard exit.id != store.config.currentExit?.id else { return }
        store.config.select(exit)
        if tunnel.isRunning { Task { await tunnel.connect(store.config) } }
    }

    private func pasteLink() {
        pasteError = nil
        pasteNote = nil
        guard let text = UIPasteboard.general.string else {
            pasteError = "The clipboard is empty. Copy the mqvpn:// link first."
            return
        }
        let found = ExitLink.parseAll(text)
        guard !found.isEmpty else {
            pasteError = "That isn't a server link. It should start with mqvpn:// and include key=…"
            return
        }
        var last: Exit?
        var config = store.config
        for exit in found { last = config.upsert(exit) }
        store.config = config
        if found.count == 1, let one = last, one.name == one.host {
            editing = one   // a bare link: let them name it
        } else if found.count > 1 {
            pasteNote = "Added \(found.count) locations. Tap one to use it."
        }
    }
}

private struct ExitRow: View {
    let exit: Exit
    let active: Bool
    let select: () -> Void
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(exit.flag).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(exit.name).font(.body.weight(.medium))
                Text(exit.address).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if active {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.btAccent)
            }
            Button(action: edit) {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }
}

struct ExitEditor: View {
    let original: Exit?
    let onSave: (Exit) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var flag = "🌐"
    @State private var address = ""
    @State private var key = ""
    @State private var pin = ""
    @State private var insecure = false
    @State private var showKey = false
    @State private var link = ""

    private var parsed: (host: String, port: Int)? {
        let t = address.trimmingCharacters(in: .whitespaces)
        guard let colon = t.lastIndex(of: ":"), let port = Int(t[t.index(after: colon)...]),
              (1...65535).contains(port) else { return nil }
        let host = String(t[..<colon])
        if host.isEmpty { return nil }
        return (host: host, port: port)
    }

    private var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if parsed == nil { return "Address must look like 104.64.96.147:443." }
        if key.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the server key." }
        return nil
    }

    var body: some View {
        Form {
            Section {
                TextField("mqvpn://…", text: $link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onChange(of: link) { text in
                        if let e = ExitLink.parse(text) {
                            address = e.address
                            key = e.key
                            pin = e.pin
                            if name.isEmpty { name = e.host }
                        }
                    }
            } header: {
                Text("Server link (fills everything in)")
            }
            Section {
                HStack {
                    TextField("🌐", text: $flag).frame(width: 44)
                    TextField("Name, e.g. Miami", text: $name)
                }
                TextField("Address  ip:port", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
            } header: {
                Text("Location")
            } footer: {
                Text("The flag is any emoji. The address is your server's IP and the engine's UDP port (yours is 443).")
            }
            Section {
                HStack {
                    if showKey {
                        TextField("Key", text: $key)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                    } else {
                        SecureField("Key", text: $key)
                    }
                    Button { showKey.toggle() } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                }
                TextField("Certificate pin (optional)", text: $pin)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Toggle("Skip certificate check", isOn: $insecure)
            } header: {
                Text("Security")
            } footer: {
                Text("The key proves it's you. The pin makes sure you're talking to your own server; the link includes it. Only skip the certificate check for testing: anyone in between could pretend to be your server.")
            }
            if let problem {
                Section { Text(problem).foregroundColor(.btBad).font(.footnote) }
            }
        }
        .navigationTitle(original == nil ? "New location" : "Edit location")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let p = parsed else { return }
                    var e = original ?? Exit(name: "", host: "", key: "")
                    e.name = name.trimmingCharacters(in: .whitespaces)
                    e.flag = flag.isEmpty ? "🌐" : String(flag.prefix(2))
                    e.host = p.host
                    e.port = p.port
                    e.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    e.pin = pin.trimmingCharacters(in: .whitespacesAndNewlines)
                    e.insecure = insecure
                    onSave(e)
                    dismiss()
                }
                .disabled(problem != nil)
            }
        }
        .onAppear {
            if let o = original {
                name = o.name
                flag = o.flag
                address = o.address
                key = o.key
                pin = o.pin
                insecure = o.insecure
            }
        }
    }
}

// MARK: - Countries through a VPN provider

enum Countries {
    /// Adds (or refreshes) the server's countries as locations; returns how many.
    @MainActor
    static func add(_ s: ServerAgent.Status, to store: ConfigStore) -> Int {
        guard let base = store.config.currentExit, base.relayed != true else { return 0 }
        var config = store.config
        for l in s.locations {
            config.upsert(Exit(name: l.name, flag: l.flag, host: base.host, port: l.port, key: base.key,
                               pin: base.pin, insecure: base.insecure, relayed: true))
        }
        store.config = config
        return s.locations.count
    }
}

private struct ProviderSignInSheet: View {
    let agent: ServerAgent?
    let done: (String) -> Void
    @EnvironmentObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Proton VPN"
    @State private var username = ""
    @State private var password = ""
    @State private var showPassword = false
    @State private var files: [(name: String, data: Data)] = []
    @State private var picking = false
    @State private var oneAtATime = true
    @State private var busy = false
    @State private var error: String?

    private var ready: Bool {
        agent != nil && !username.isEmpty && !password.isEmpty && !files.isEmpty && !busy
    }

    var body: some View {
        Form {
            Section {
                TextField("Provider name", text: $name)
                TextField("OpenVPN username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                HStack {
                    // iOS clears a hidden password when you come back to it and type: show it to edit
                    if showPassword {
                        TextField("OpenVPN password", text: $password)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                    } else {
                        SecureField("OpenVPN password", text: $password)
                            .textContentType(.password)
                    }
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                }
                Button("Paste username and password") { pasteLogin() }
                    .font(.footnote)
            } header: {
                Text("Login")
            } footer: {
                Text("The provider's OpenVPN (manual setup) login, not your account login. Proton VPN: account.protonvpn.com → Account → OpenVPN / IKEv2 username. It is kept on your server only.")
            }
            Section {
                Button {
                    picking = true
                } label: {
                    Label(files.isEmpty ? "Choose .ovpn or .zip files" : "Choose again", systemImage: "folder")
                }
                ForEach(files.indices, id: \.self) { i in
                    Text(files[i].name).font(.footnote)
                }
            } header: {
                Text("Server files")
            } footer: {
                Text("Proton VPN: account.protonvpn.com → Downloads → OpenVPN configuration files → Router, UDP, then download the countries you want. One file per country is enough.")
            }
            Section {
                Toggle("One country at a time", isOn: $oneAtATime)
            } footer: {
                Text("Free plans allow one connection: picking another country stops the one before. Turn this off for a paid plan (up to 5 at once).")
            }
            if busy {
                Section {
                    HStack {
                        ProgressView()
                        Text("Setting up the countries on your server. The first time takes a minute or two.")
                            .font(.footnote)
                    }
                }
            }
            if let error {
                Section { Text(error).foregroundColor(.btBad).font(.footnote) }
            }
        }
        .navigationTitle("Sign in to a VPN provider")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Sign in", action: submit).disabled(!ready)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var picked: [(name: String, data: Data)] = []
            for u in urls {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                if let d = try? Data(contentsOf: u) { picked.append((Self.safeName(u.lastPathComponent), d)) }
            }
            let total = picked.reduce(0) { $0 + $1.data.count }
            if total > 6 * 1024 * 1024 {
                error = "Those files are too big together (over 6 MB). Pick fewer countries."
            } else {
                error = nil
                files = picked
            }
        }
    }

    /// Proton shows the OpenVPN username and password on one page: copy
    /// them as two lines (or "username password") and paste both at once.
    private func pasteLogin() {
        let parts = (UIPasteboard.general.string ?? "")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        if parts.count >= 2 {
            username = parts[0]
            password = parts[1]
        } else if let one = parts.first {
            if username.isEmpty { username = one } else { password = one }
        }
    }

    /// The agent takes letters, digits, spaces and ._()+- in file names.
    static func safeName(_ n: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 ._()+-")
        var out = String(n.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        if let f = out.unicodeScalars.first, !CharacterSet.alphanumerics.contains(f) { out = "f" + out }
        return out
    }

    private func submit() {
        guard let agent else { return }
        busy = true
        error = nil
        Task {
            do {
                let s = try await agent.signIn(name: name, username: username, password: password,
                                               files: files, maxActive: oneAtATime ? 1 : 5)
                let n = Countries.add(s, to: store)
                done("Signed in to \(s.provider?.name ?? name): \(n) countries added to Location.")
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
