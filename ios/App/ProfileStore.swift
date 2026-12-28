// Profiles on this iPhone: one .conf text file each, in the app's Documents
// folder (visible in Files → On My iPhone → Bondtun, so a profile can be
// dropped in from anywhere). One profile is in use; the screens edit it and
// every change is written straight back into its text.
import Foundation

struct ProfileInfo: Identifiable, Equatable {
    let name: String
    var id: String { name }
    let managed: ManagedInfo?
    let lastUpdated: Date?
}

@MainActor
final class ConfigStore: ObservableObject {
    /// The profile in use, as the screens edit it.
    @Published var config: AppConfig {
        didSet { if !loading && config != oldValue { configEdited(from: oldValue) } }
    }
    /// Its text, exactly as saved.
    @Published private(set) var text = ""
    @Published private(set) var diagnostics: [ProfileDiagnostic] = []
    @Published private(set) var profiles: [ProfileInfo] = []
    @Published private(set) var activeName = "Default"
    /// Result of the last profile update from a link, for the Profile screen.
    @Published var note: String?

    private var loading = false
    private let fm = FileManager.default
    private static let activeKey = "bondtun.profile.active"
    private static let updatedKey = "bondtun.profile.updated"
    private static let onDemandKey = "bondtun.ondemand.default.on"
    private static let legacyKey = "bondtun.config.v4"

    var folder: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func url(_ name: String) -> URL { folder.appendingPathComponent(name + ".conf") }

    var activeManaged: ManagedInfo? { ProfileCodec.managedInfo(text) }

    init() {
        config = AppConfig()
        bootstrap()
    }

    private func bootstrap() {
        reloadList()
        if profiles.isEmpty {
            var first = ProfileCodec.template()
            if let data = UserDefaults.standard.data(forKey: Self.legacyKey),
               let old = try? JSONDecoder().decode(LegacyConfigV4.self, from: data) {
                first = ProfileCodec.migrate(old)
            }
            write(first, to: "Default")
            reloadList()
        }
        dropCappedWifi()
        dropOldOnDemandDefault()
        let wanted = UserDefaults.standard.string(forKey: Self.activeKey) ?? "Default"
        open(profiles.contains { $0.name == wanted } ? wanted : (profiles.first?.name ?? "Default"))
    }

    /// Profiles from the capped-Wi-Fi builds go back to wifi = on (ProfileCodec.dropCappedWifi).
    private func dropCappedWifi() {
        for p in profiles {
            if let t = read(p.name) {
                let plain = ProfileCodec.dropCappedWifi(t)
                if plain != t { write(plain, to: p.name) }
            }
        }
    }

    /// Once per phone: "on-demand = false" from before it was on by default
    /// (ProfileCodec.dropOldOnDemandDefault).
    private func dropOldOnDemandDefault() {
        guard !UserDefaults.standard.bool(forKey: Self.onDemandKey) else { return }
        for p in profiles {
            if let t = read(p.name) {
                let new = ProfileCodec.dropOldOnDemandDefault(t)
                if new != t { write(new, to: p.name) }
            }
        }
        UserDefaults.standard.set(true, forKey: Self.onDemandKey)
    }

    // MARK: files

    private func write(_ text: String, to name: String) {
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? text.data(using: .utf8)?.write(to: url(name), options: .atomic)
    }

    private func read(_ name: String) -> String? {
        guard let d = try? Data(contentsOf: url(name)) else { return nil }
        return String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self)
    }

    private var updated: [String: Date] {
        get { (UserDefaults.standard.dictionary(forKey: Self.updatedKey) as? [String: Date]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.updatedKey) }
    }

    func reloadList() {
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let stamps = updated
        profiles = files.filter { $0.pathExtension.lowercased() == "conf" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { name in
                let head = (try? String(contentsOf: url(name), encoding: .utf8))?.prefix(400) ?? ""
                return ProfileInfo(name: name, managed: ProfileCodec.managedInfo(String(head)),
                                   lastUpdated: stamps[name])
            }
    }

    /// A name no profile has yet (letters, digits, spaces, - and _ only).
    func uniqueName(_ wanted: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        var base = String(wanted.unicodeScalars.filter { allowed.contains($0) }).trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "Profile" }
        var name = base
        var n = 2
        while profiles.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    // MARK: the profile in use

    /// Loads a profile and makes it the one in use.
    func open(_ name: String) {
        let t = read(name) ?? ProfileCodec.template()
        let parsed = ProfileCodec.parse(t)
        loading = true
        config = parsed.config
        loading = false
        text = t
        diagnostics = parsed.diagnostics
        activeName = name
        UserDefaults.standard.set(name, forKey: Self.activeKey)
    }

    /// A screen changed a setting, a rule or a location: write just that into the text.
    private func configEdited(from old: AppConfig) {
        let newText = ProfileCodec.write(config: config, previous: old, into: text)
        text = newText
        diagnostics = ProfileCodec.parse(newText).diagnostics
        write(newText, to: activeName)
    }

    /// Saves text typed in the editor; returns its problems.
    @discardableResult
    func saveText(_ t: String) -> [ProfileDiagnostic] {
        write(t, to: activeName)
        open(activeName)
        reloadList()
        return diagnostics
    }

    /// Picks up profiles added, changed or removed in the Files app.
    func rescan() {
        reloadList()
        if !profiles.contains(where: { $0.name == activeName }) {
            if let first = profiles.first { open(first.name) } else { bootstrap() }
        } else if let onDisk = read(activeName), onDisk != text {
            open(activeName)
        }
    }

    /// Replaces the profile in use with the full default, keeping its
    /// locations, rules, team key and device name.
    func resetToDefault() {
        var keep = AppConfig()
        keep.rules = config.rules
        keep.exits = config.exits
        for id in [K.location, K.backupLocation, K.teamKey, K.deviceName, K.peers] where config.isSet(id) {
            keep.values[id] = config.values[id]
        }
        saveText(ProfileCodec.render(keep))
    }

    // MARK: managing profiles

    @discardableResult
    func create(name: String, text: String, open: Bool = true) -> String {
        reloadList()
        let n = uniqueName(name)
        write(text, to: n)
        reloadList()
        if open { self.open(n) }
        return n
    }

    /// A new profile with every setting at its default and this profile's locations.
    func createFull(name: String) {
        create(name: name, text: ProfileCodec.template(rules: RulePresets.calls, exits: config.exits))
    }

    func duplicate(_ name: String) {
        guard let t = read(name) else { return }
        // a copy is yours to change: it no longer updates from the link
        let body = t.hasPrefix("#!MANAGED-CONFIG")
            ? String(t.drop(while: { $0 != "\n" }).dropFirst()) : t
        create(name: "\(name) copy", text: body, open: false)
    }

    func rename(_ name: String, to wanted: String) {
        guard name != wanted, let t = read(name) else { return }
        let n = uniqueName(wanted)
        write(t, to: n)
        try? fm.removeItem(at: url(name))
        var stamps = updated
        stamps[n] = stamps.removeValue(forKey: name)
        updated = stamps
        reloadList()
        if activeName == name { open(n) }
    }

    func delete(_ name: String) {
        try? fm.removeItem(at: url(name))
        var stamps = updated
        stamps.removeValue(forKey: name)
        updated = stamps
        reloadList()
        if activeName == name {
            if let first = profiles.first { open(first.name) } else { bootstrap() }
        }
    }

    /// Copies a .conf (or any text file) picked in Files into Bondtun.
    func importFile(_ src: URL) throws -> String {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: src)
        guard let t = String(data: data, encoding: .utf8), !t.isEmpty else {
            throw NSError(domain: "Bondtun", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "That file isn't text."])
        }
        return create(name: src.deletingPathExtension().lastPathComponent, text: t, open: false)
    }

    /// Downloads a profile from a link; it keeps updating from there.
    func addFromLink(_ link: URL, name: String, interval: TimeInterval) async throws -> String {
        let body = try await download(link)
        let head = "#!MANAGED-CONFIG \(link.absoluteString) interval=\(Int(interval)) strict=false"
        // this phone's locations and team key come along (the link has none of its own)
        let t = ProfileCodec.keepLocal(remote: body.hasPrefix("#!MANAGED-CONFIG") ? body : head + "\n" + body,
                                       local: text)
        let n = create(name: name.isEmpty ? (link.deletingPathExtension().lastPathComponent) : name,
                       text: t, open: false)
        var stamps = updated
        stamps[n] = Date()
        updated = stamps
        reloadList()
        return n
    }

    private func download(_ link: URL) async throws -> String {
        var req = URLRequest(url: link, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Bondtun", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "Bondtun", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "The link answered with error \(http.statusCode)."])
        }
        guard let t = String(data: data, encoding: .utf8), t.contains("[") else {
            throw NSError(domain: "Bondtun", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "That link didn't return a profile."])
        }
        return t
    }

    /// Updates profiles that come from a link: those whose interval has passed, or all with `force`.
    func refreshManaged(force: Bool, only: String? = nil) async {
        for p in profiles {
            guard let m = p.managed, only == nil || only == p.name else { continue }
            if !force, let last = p.lastUpdated, Date().timeIntervalSince(last) < m.interval { continue }
            do {
                var body = try await download(m.url)
                if !body.hasPrefix("#!MANAGED-CONFIG") {
                    body = "#!MANAGED-CONFIG \(m.url.absoluteString) interval=\(Int(m.interval)) strict=false\n" + body
                }
                body = ProfileCodec.keepLocal(remote: body, local: read(p.name) ?? "")
                var stamps = updated
                stamps[p.name] = Date()
                updated = stamps
                if read(p.name) != body {
                    write(body, to: p.name)
                    if p.name == activeName { open(p.name) }
                }
                note = "\(p.name) updated from its link."
            } catch {
                note = "Couldn't update \(p.name): \(error.localizedDescription)"
            }
        }
        reloadList()
    }
}
