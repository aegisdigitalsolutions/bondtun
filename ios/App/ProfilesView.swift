import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Profile tab

struct ProfilesView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var importing = false
    @State private var pasting = false
    @State private var linking = false
    @State private var renaming: ProfileInfo?
    @State private var creating = false
    @State private var newName = ""
    @State private var deleting: ProfileInfo?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { TestModeView() } label: {
                        Label("Test mode", systemImage: "testtube.2")
                    }
                    NavigationLink { KeyFormView(section: "General") } label: {
                        Label("General", systemImage: "gearshape")
                    }
                    NavigationLink { KeyFormView(section: "Engine") } label: {
                        Label("Engine", systemImage: "cpu")
                    }
                    NavigationLink { KeyFormView(section: "Lines") } label: {
                        Label("Lines", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    NavigationLink { KeyFormView(section: "BBR2") } label: {
                        Label("BBR2", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink { KeyFormView(section: "BBR") } label: {
                        Label("BBR", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink { RulesView() } label: {
                        HStack {
                            Label("Rules", systemImage: "list.bullet.rectangle")
                            Spacer()
                            Text("\(store.config.rules.filter { $0.enabled }.count) on").foregroundColor(.secondary)
                        }
                    }
                    NavigationLink { LocationsView() } label: {
                        HStack {
                            Label("Locations", systemImage: "globe")
                            Spacer()
                            Text("\(store.config.exits.count)").foregroundColor(.secondary)
                        }
                    }
                    NavigationLink { ProfileTextView() } label: {
                        Label("Edit as text", systemImage: "doc.plaintext")
                    }
                } header: {
                    Text("\(store.activeName) · in use")
                } footer: {
                    if let m = store.activeManaged {
                        Text("This profile updates itself from \(m.url.host ?? "its link"). Changes you make here are replaced at the next update; duplicate it to keep your own.")
                    } else {
                        Text("Every change is saved into the profile's text and applies on its own while connected.")
                    }
                }

                if !store.diagnostics.isEmpty {
                    Section("Notes on this profile") {
                        ForEach(store.diagnostics) { DiagnosticRow(d: $0) }
                    }
                }

                Section {
                    ForEach(store.profiles) { p in
                        ProfileRow(p: p, active: p.name == store.activeName)
                            .contentShape(Rectangle())
                            .onTapGesture { if p.name != store.activeName { store.open(p.name) } }
                            .swipeActions {
                                Button(role: .destructive) { deleting = p } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button { newName = p.name; renaming = p } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                .tint(.btAccent)
                            }
                            .contextMenu {
                                Button { store.duplicate(p.name) } label: {
                                    Label("Duplicate", systemImage: "plus.square.on.square")
                                }
                                Button { newName = p.name; renaming = p } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                ShareLink(item: store.url(p.name)) {
                                    Label("Share the file", systemImage: "square.and.arrow.up")
                                }
                                if p.managed != nil {
                                    Button {
                                        Task { await store.refreshManaged(force: true, only: p.name) }
                                    } label: {
                                        Label("Update now", systemImage: "arrow.clockwise")
                                    }
                                }
                                Button(role: .destructive) { deleting = p } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text("Profiles")
                } footer: {
                    Text("Tap one to use it; long-press for more. Profiles are .conf text files, so you can also drop them into Files → On My iPhone → Bondtun.")
                }

                Section {
                    Button { newName = "New profile"; creating = true } label: {
                        Label("New full profile", systemImage: "plus")
                    }
                    Button { importing = true } label: {
                        Label("Import from Files", systemImage: "folder")
                    }
                    Button { pasting = true } label: {
                        Label("Paste a profile", systemImage: "doc.on.clipboard")
                    }
                    Button { linking = true } label: {
                        Label("Add from a link", systemImage: "link")
                    }
                    if let note = message ?? store.note {
                        Text(note).font(.footnote).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Add a profile")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Profile")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    var names: [String] = []
                    var failed: [String] = []
                    for u in urls {
                        if let n = try? store.importFile(u) { names.append(n) } else { failed.append(u.lastPathComponent) }
                    }
                    message = (names.isEmpty ? "" : "Imported \(names.joined(separator: ", ")). Tap one to use it. ")
                        + (failed.isEmpty ? "" : "Couldn't read \(failed.joined(separator: ", ")).")
                case .failure(let e):
                    message = "Couldn't import: \(e.localizedDescription)"
                }
            }
            .sheet(isPresented: $pasting) { NavigationStack { PasteProfileSheet() } }
            .sheet(isPresented: $linking) { NavigationStack { LinkProfileSheet() } }
            .alert("Rename profile", isPresented: Binding(get: { renaming != nil },
                                                          set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") {
                    if let p = renaming { store.rename(p.name, to: newName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
            .alert("New full profile", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Create") { store.createFull(name: newName) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every setting at its default, with this profile's locations.")
            }
            .confirmationDialog("Delete \(deleting?.name ?? "")?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let p = deleting { store.delete(p.name) }
                    deleting = nil
                }
            }
        }
    }
}

private struct ProfileRow: View {
    let p: ProfileInfo
    let active: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                .foregroundColor(active ? .btAccent : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).font(.body.weight(active ? .semibold : .regular))
                if let m = p.managed {
                    Text("Updates from \(m.url.host ?? "a link")" + (p.lastUpdated.map { " · \(Self.age($0))" } ?? ""))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
            if p.managed != nil { Image(systemName: "link").foregroundColor(.secondary) }
        }
    }

    static func age(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }
}

struct DiagnosticRow: View {
    let d: ProfileDiagnostic

    var body: some View {
        Label {
            Text(d.line > 0 ? "Line \(d.line): \(d.message)" : d.message).font(.footnote)
        } icon: {
            Image(systemName: d.isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(d.isError ? .btBad : .btWarn)
        }
    }
}

// MARK: - Every setting of one section

struct KeyFormView: View {
    let section: String
    @State private var showAdvanced = false

    var body: some View {
        let keys = ProfileKeys.keys(in: section)
        let advanced = keys.filter { $0.advanced }
        Form {
            Section {
                ForEach(keys.filter { !$0.advanced }) { KeyRow(key: $0) }
            } header: {
                if section == "BBR2" || section == "BBR" {
                    Text("How this phone sends (uploads) while congestion is \(section.lowercased()). "
                         + "Nothing is preset: a number you leave unset keeps the protocol's own, shown in grey.")
                        .textCase(nil)
                }
            } footer: {
                Text("Long-press a setting to put it back to its default.")
            }
            if !advanced.isEmpty {
                Section {
                    DisclosureGroup("Advanced (\(advanced.count))", isExpanded: $showAdvanced) {
                        ForEach(advanced) { KeyRow(key: $0) }
                    }
                }
            }
        }
        .navigationTitle(section)
    }
}

private struct KeyRow: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var tunnel: TunnelService
    let key: ProfileKey
    @State private var draft = ""
    @State private var error: String?

    private var shown: String { store.config.values[key.id] ?? key.defaultValue ?? "" }
    /// Set to a number outside the usual range: said, never refused.
    private var unusual: String? { store.config.values[key.id].flatMap(key.unusual) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            control
            Hint(key.note)
            if let error {
                Text(error).font(.footnote).foregroundColor(.btBad)
            } else if let unusual {
                Text(unusual).font(.footnote).foregroundColor(.btWarn)
            }
            // [BBR2] / [BBR]: whether this phone and the server use it (engine-patches.sh 13)
            if key.section == "BBR2" || key.section == "BBR",
               store.config.values[key.id] != nil,
               let s = CcStatus.line(keyID: key.id, info: tunnel.snapshot?.tunnel,
                                     askServer: ProfileKey.bool(store.config.values[K.serverScheduler] ?? "true") ?? true) {
                Text(s.text).font(.footnote)
                    .foregroundColor(s.tone == .ok ? .btGood : s.tone == .warn ? .btWarn : .btBad)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            if store.config.isSet(key.id) {
                Button(key.protocolValue.map { "Use the protocol's (\($0))" }
                       ?? "Use the default" + (key.defaultValue.map { $0.isEmpty ? "" : " (\($0))" } ?? "")) {
                    store.config.set(key.id, nil)
                    draft = shown
                    error = nil
                }
            }
        }
    }

    private var title: some View {
        HStack(spacing: 6) {
            Text(key.name).font(.body.monospaced())
            if !store.config.isSet(key.id) { Pill(text: key.protocolValue == nil ? "default" : "protocol", color: .secondary) }
        }
    }

    @ViewBuilder private var control: some View {
        switch key.kind {
        case .bool:
            Toggle(isOn: Binding(get: { store.config.bool(key.id) },
                                 set: { store.config.set(key.id, $0 ? "true" : "false") })) { title }
        case .choice(let options):
            Picker(selection: Binding(
                get: {
                    let v = shown.lowercased()
                    return options.contains(v) ? v : ""
                },
                set: { store.config.set(key.id, $0.isEmpty ? nil : $0) })) {
                if key.defaultValue == nil { Text("engine default").tag("") }
                ForEach(options, id: \.self) { Text($0).tag($0) }
            } label: { title }
        default:
            title
            HStack {
                TextField(placeholder, text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(keyboard)
                    .font(.body.monospaced())
                    .onSubmit(commit)
                Button("Save", action: commit)
                    .buttonStyle(.borderless)
                    .disabled(draft == shown)
            }
            .onAppear { draft = shown }
            .onChange(of: store.config.values[key.id]) { _ in draft = shown }
            if key.id == K.dnsServer {
                Menu("Use a preset") {
                    ForEach(DNSPreset.allCases) { p in
                        Button(p.title) {
                            store.config.set(key.id, p.servers.joined(separator: ", "))
                            draft = shown
                        }
                    }
                }
                .font(.footnote)
            }
        }
    }

    private var placeholder: String {
        if let p = key.protocolValue { return p }
        switch key.kind {
        case .int(let r, let zero): return (zero ? "usually 0 or " : "usually ") + "\(r.lowerBound)-\(r.upperBound)"
        case .ips: return "1.1.1.1, 8.8.8.8"
        case .ports: return "443"
        case .names: return "Home, Office"
        case .host: return "www.google.com"
        case .copyPorts: return "off, all-udp or 5060, 3478"
        default: return key.defaultValue ?? ""
        }
    }

    private var keyboard: UIKeyboardType {
        switch key.kind {
        case .int, .ports, .ips, .decimal, .decimals: return .numbersAndPunctuation
        default: return .default
        }
    }

    /// An empty number goes back to the default (or the protocol's own).
    private var clearsToDefault: Bool {
        if key.protocolValue != nil { return true }
        if case .int = key.kind { return true }
        return false
    }

    private func commit() {
        let v = draft.trimmingCharacters(in: .whitespaces)
        if v.isEmpty, clearsToDefault {
            store.config.set(key.id, nil)   // empty number: back to the default
            error = nil
            draft = shown
            return
        }
        if let p = key.problem(v) {
            error = p
            return
        }
        error = nil
        store.config.set(key.id, v)
    }
}

// MARK: - The whole profile as text

struct ProfileTextView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var draft = ""
    @State private var problems: [ProfileDiagnostic] = []

    var body: some View {
        List {
            Section {
                TextEditor(text: $draft)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: 440)
            } footer: {
                if let m = store.activeManaged {
                    Text("This profile updates itself from \(m.url.host ?? "its link"); edits are replaced at the next update.")
                } else {
                    Text("Save applies it right away (while connected, the tunnel reconnects for a second).")
                }
            }
            if !problems.isEmpty {
                Section("Problems") {
                    ForEach(problems) { DiagnosticRow(d: $0) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(store.activeName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("Revert") {
                    draft = store.text
                    problems = store.diagnostics
                }
                .disabled(draft == store.text)
                Button("Save") { problems = store.saveText(draft) }
                    .disabled(draft == store.text)
            }
        }
        .onAppear {
            draft = store.text
            problems = store.diagnostics
        }
        .onChange(of: draft) { problems = ProfileCodec.parse($0).diagnostics }
    }
}

// MARK: - Adding profiles

private struct PasteProfileSheet: View {
    @EnvironmentObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Pasted"
    @State private var text = ""

    var body: some View {
        let errors = ProfileCodec.parse(text).diagnostics.filter { $0.isError }.count
        Form {
            Section("Name") {
                TextField("Name", text: $name)
            }
            Section {
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: 300)
                Button("Paste from the clipboard") { text = UIPasteboard.general.string ?? "" }
            } header: {
                Text("Profile text")
            } footer: {
                if text.isEmpty {
                    Text("A whole profile: [General], [Engine], [Lines], [Rule], [Location].")
                } else {
                    Text(errors == 0 ? "Looks good." : "\(errors) line\(errors == 1 ? "" : "s") can't be used; you can fix them after saving.")
                }
            }
        }
        .navigationTitle("Paste a profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    store.create(name: name, text: text)
                    dismiss()
                }
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear {
            if let c = UIPasteboard.general.string, c.contains("[") { text = c }
        }
    }
}

private struct LinkProfileSheet: View {
    @EnvironmentObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var name = ""
    @State private var hours = 24
    @State private var busy = false
    @State private var error: String?

    private var url: URL? {
        let t = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), let s = u.scheme?.lowercased(), s == "https" || s == "http", u.host != nil else { return nil }
        return u
    }

    var body: some View {
        Form {
            Section {
                TextField("https://…/bondtun.conf", text: $link)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                TextField("Name (optional)", text: $name)
            } footer: {
                Text("Bondtun downloads the profile now, then again by itself, so a profile kept at a link reaches your phone without a new app build.")
            }
            Section {
                Picker("Update every", selection: $hours) {
                    Text("hour").tag(1)
                    Text("6 hours").tag(6)
                    Text("day").tag(24)
                    Text("week").tag(168)
                }
            }
            if let error {
                Section { Text(error).foregroundColor(.btBad).font(.footnote) }
            }
        }
        .navigationTitle("Add from a link")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if busy {
                    ProgressView()
                } else {
                    Button("Add") {
                        guard let url else { return }
                        busy = true
                        error = nil
                        Task {
                            do {
                                let n = try await store.addFromLink(url, name: name, interval: TimeInterval(hours * 3600))
                                store.open(n)
                                dismiss()
                            } catch {
                                self.error = "Couldn't download it: \(error.localizedDescription)"
                            }
                            busy = false
                        }
                    }
                    .disabled(url == nil)
                }
            }
        }
    }
}
