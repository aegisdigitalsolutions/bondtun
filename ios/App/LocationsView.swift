import SwiftUI
import UIKit

/// Reads an mqvpn:// link (what `mqvpn-server-info` prints on the server).
enum ExitLink {
    /// One mqvpn://host:port?key=…&pin=… link. Bondtun's server also adds
    /// name=, flag= and relay=1 (a location it reaches through another VPN).
    static func parse(_ text: String, name: String = "") -> Exit? {
        // Terminals wrap long links and wrap them in quotes: drop both.
        var t = text.components(separatedBy: .whitespacesAndNewlines).joined()
        if let r = t.range(of: "mqvpn://", options: .caseInsensitive) { t = String(t[r.lowerBound...]) }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "'\"`<>,;"))
        guard let c = URLComponents(string: t), c.scheme?.lowercased() == "mqvpn",
              let host = c.host, !host.isEmpty else { return nil }
        let items = c.queryItems ?? []
        func value(_ n: String) -> String? {
            guard let v = items.first(where: { $0.name == n })?.value, !v.isEmpty else { return nil }
            return v
        }
        guard let key = value("key") else { return nil }
        let pin = value("pin") ?? ""
        let port = c.port ?? 443
        let shown = name.isEmpty ? (value("name") ?? host) : name
        return Exit(name: shown, flag: value("flag") ?? "🌐", host: host, port: port, key: key, pin: pin,
                    relayed: value("relay") == "1" ? true : nil)
    }

    /// Every link in a pasted block (the server prints one per location).
    static func parseAll(_ text: String) -> [Exit] {
        let joined = text.components(separatedBy: .whitespacesAndNewlines).joined()
        return joined.components(separatedBy: "mqvpn://").dropFirst()
            .compactMap { $0.isEmpty ? nil : parse("mqvpn://" + $0) }
    }
}

struct LocationsView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    @State private var editing: Exit?
    @State private var adding = false
    @State private var pasteError: String?
    @State private var pasteNote: String?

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
                    store.config.exits.remove(atOffsets: idx)
                    if !store.config.exits.contains(where: { $0.id == store.config.activeExit }) {
                        store.config.activeExit = store.config.exits.first?.id
                    }
                }
                .onMove { from, to in store.config.exits.move(fromOffsets: from, toOffset: to) }
                if store.config.exits.isEmpty {
                    Text("No locations yet").foregroundColor(.secondary)
                }
            } header: {
                Text("Exit servers")
            } footer: {
                Text("Your traffic leaves the internet from the location you pick, so websites see that server's address. Tap one to use it.")
            }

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
                    if let i = store.config.exits.firstIndex(where: { $0.id == saved.id }) {
                        store.config.exits[i] = saved
                    }
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                ExitEditor(original: nil) { saved in
                    store.config.exits.append(saved)
                    if store.config.activeExit == nil { store.config.activeExit = saved.id }
                }
            }
        }
    }

    private func select(_ exit: Exit) {
        guard exit.id != store.config.currentExit?.id else { return }
        store.config.activeExit = exit.id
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
        var firstID: UUID?
        for var exit in found {
            if let i = store.config.exits.firstIndex(where: { $0.host == exit.host && $0.port == exit.port }) {
                exit.id = store.config.exits[i].id
                // keep a name you gave it, unless the server named it
                if exit.name == exit.host { exit.name = store.config.exits[i].name }
                if exit.flag == "🌐" { exit.flag = store.config.exits[i].flag }
                store.config.exits[i] = exit
            } else {
                store.config.exits.append(exit)
            }
            last = exit
            if firstID == nil { firstID = exit.id }
        }
        if store.config.activeExit == nil { store.config.activeExit = firstID }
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
        if parsed == nil { return "Address must look like 104.64.96.147:10020." }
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
                Text("The flag is any emoji. The address is your server's IP and the engine's UDP port (yours is 10020).")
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
