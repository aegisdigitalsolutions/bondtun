// The way into your server from inside Bondtun (More → Switches → Server
// buttons / Server terminal). SSH on the phone's own Wi-Fi or cellular, not
// through the tunnel, so it works when Bondtun is what's broken. The SSH part
// is Go, shared with the Android app (serverctl/).
//
// This device's key is made here and never leaves it. It sits in the keychain
// behind Face ID, Touch ID or the passcode; the password is used once and not kept.
// Nothing here is in a profile, so no profile can turn it on.
import Foundation
import LocalAuthentication
import Security
import Serverctl
import SwiftUI

enum ServerControlSwitch {
    static let buttons = "bondtun.server.buttons"
    static let terminal = "bondtun.server.terminal"
}

struct ServerRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var host: String
    var port = 22
    var user = "root"
    /// The server's own key, approved the first time.
    var hostKey = ""
    /// This device's key has worked here.
    var ready = false
}

struct ServerButton: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let confirm: String

    static let all: [ServerButton] =
        (try? JSONDecoder().decode([ServerButton].self, from: Data(ServerctlActions().utf8))) ?? []
}

struct ServerStatusRow: Decodable {
    let title: String
    let value: String
    let state: String
}

@MainActor
final class ServerControl: ObservableObject {
    static let shared = ServerControl()

    /// A server whose key has not been approved yet: shown, then asked.
    struct Newcomer {
        let hostKey: String
        let fingerprint: String
        let password: String
    }

    @Published private(set) var unlocked = false
    @Published private(set) var servers: [ServerRecord] = []
    @Published private(set) var selected: UUID?
    @Published private(set) var busy: String?
    @Published private(set) var client: ServerctlClient?
    @Published private(set) var rows: [ServerStatusRow] = []
    @Published var newcomer: Newcomer?
    @Published var problem: String?
    /// The saved server key doesn't match: offers to forget it.
    @Published private(set) var changed = false

    private var key = ""
    /// Goes up whenever a connection being made is no longer wanted.
    private var turn = 0
    private var screens = 0
    private var awaySince: Date?
    private static let recordsKey = "bondtun.server.records"
    private static let selectedKey = "bondtun.server.selected"
    private static let stayUnlocked: TimeInterval = 120

    var current: ServerRecord? { servers.first { $0.id == selected } ?? servers.first }

    private init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: Self.recordsKey),
           let saved = try? JSONDecoder().decode([ServerRecord].self, from: data) { servers = saved }
        selected = d.string(forKey: Self.selectedKey).flatMap(UUID.init)
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(servers), forKey: Self.recordsKey)
        UserDefaults.standard.set(selected?.uuidString, forKey: Self.selectedKey)
    }

    private func change(_ id: UUID, _ edit: (inout ServerRecord) -> Void) {
        guard let i = servers.firstIndex(where: { $0.id == id }) else { return }
        edit(&servers[i])
        save()
    }

    // MARK: servers

    func add(_ r: ServerRecord) {
        servers.append(r)
        select(r.id)
    }

    func select(_ id: UUID) {
        disconnect()
        selected = id
        save()
        if unlocked, current?.ready == true { Task { await connect() } }
    }

    /// Another address or account is another server: approved and set up again.
    func update(_ r: ServerRecord) {
        guard let old = servers.first(where: { $0.id == r.id }) else { return }
        disconnect()
        change(r.id) {
            $0 = r
            if old.host != r.host || old.port != r.port { $0.hostKey = "" }
            if old.host != r.host || old.port != r.port || old.user != r.user { $0.ready = false }
        }
    }

    func forget(_ id: UUID) {
        disconnect()
        servers.removeAll { $0.id == id }
        selected = servers.first?.id
        save()
    }

    func forgetHostKey() {
        guard let r = current else { return }
        changed = false
        problem = nil
        change(r.id) { $0.hostKey = "" }
    }

    // MARK: lock

    func unlock() async {
        guard !unlocked, busy == nil else { return }
        problem = nil
        busy = "Unlocking"
        defer { busy = nil }
        do {
            let (pem, isNew) = try await DeviceKey.unlock()
            key = pem
            // a new key is on no server yet (new phone, or the passcode was removed)
            if isNew { for i in servers.indices { servers[i].ready = false }; save() }
            unlocked = true
            awaySince = screens > 0 ? nil : Date()
        } catch {
            if (error as? LAError)?.code != .userCancel { problem = error.localizedDescription }
            return
        }
        busy = nil
        if current?.ready == true { await connect() }
    }

    func lock() {
        disconnect()
        key = ""
        unlocked = false
        problem = nil
    }

    /// The server screens come and go; two minutes away from all of them, or
    /// with the app in the background, locks.
    func enter() {
        screens += 1
        back()
    }

    func leave() {
        screens -= 1
        if screens <= 0 { away() }
    }

    func away() {
        guard awaySince == nil else { return }
        let since = Date()
        awaySince = since
        Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.stayUnlocked * 1e9))
            if awaySince == since { lock() }
        }
    }

    func back() {
        if let since = awaySince, Date().timeIntervalSince(since) >= Self.stayUnlocked { lock() }
        awaySince = nil
        guard let c = client else { return }
        // iOS ends connections while the app sleeps
        Task {
            let alive = await Task.detached { c.alive() }.value
            if !alive, client === c {
                disconnect()
                if current?.ready == true { await connect() }
            }
        }
    }

    // MARK: connection

    func disconnect() {
        turn += 1
        client?.close()
        client = nil
        rows = []
        busy = nil
        changed = false
        newcomer = nil
    }

    /// With a password: signs in once with it, puts this device's key on the
    /// server, then connects with the key.
    func connect(password: String = "") async {
        guard unlocked, let r = current, busy == nil, let login = ServerctlNewLogin() else { return }
        disconnect()
        let mine = turn
        problem = nil
        busy = "Connecting"
        login.host = r.host
        login.port = r.port
        login.user = r.user
        login.hostKey = r.hostKey
        if password.isEmpty { login.privateKey = key } else { login.password = password }

        let (c, message) = await Task.detached { () -> (ServerctlClient?, String) in
            var error: NSError?
            let c = ServerctlConnect(login, PhoneLines.shared, &error)
            return (c, error?.localizedDescription ?? "")
        }.value
        guard mine == turn else { c?.close(); return }
        busy = nil
        guard let c else { explain(login, message, password: password, server: r); return }

        if !password.isEmpty {
            busy = "Adding this device's key"
            let pub = publicKey
            let failed = await Task.detached { () -> String? in
                defer { c.close() }
                do { try c.installKey(pub); return nil } catch { return error.localizedDescription }
            }.value
            guard mine == turn else { return }
            busy = nil
            if let failed { problem = failed; return }
            await connect()
            return
        }
        client = c
        change(r.id) { $0.ready = true }
        await refresh()
    }

    private func explain(_ login: ServerctlLogin, _ message: String, password: String, server r: ServerRecord) {
        switch login.problem {
        case ServerctlProblemNewHost:
            newcomer = Newcomer(hostKey: login.seenHostKey, fingerprint: login.seenFingerprint, password: password)
        case ServerctlProblemChangedHost:
            changed = true
            problem = "Stopped: this is not the server you approved before. Its key is now \(login.seenFingerprint). If you just reinstalled or replaced the server, forget the old key and connect again. If not, don't: someone could be in between."
        case ServerctlProblemAuth where !password.isEmpty:
            problem = "The server didn't take that password for \(r.user). Many servers only allow keys: use the command below instead."
        case ServerctlProblemAuth:
            change(r.id) { $0.ready = false }
            problem = "This device's key isn't on the server for \(r.user) yet."
        case ServerctlProblemUnreachable:
            problem = "Couldn't reach \(r.host) on any line. Is the server on, and is SSH open on port \(r.port)?"
        default:
            problem = message
        }
    }

    func approve(_ n: Newcomer) async {
        guard let r = current else { return }
        newcomer = nil
        change(r.id) { $0.hostKey = n.hostKey }
        await connect(password: n.password)
    }

    func refresh() async {
        guard let c = client else { return }
        let (text, failed) = await Task.detached { () -> (String, String?) in
            var error: NSError?
            let text = c.status(&error)
            return (text, error?.localizedDescription)
        }.value
        guard client === c else { return }
        if let failed { problem = failed; return }
        rows = (try? JSONDecoder().decode([ServerStatusRow].self, from: Data(text.utf8))) ?? []
    }

    /// Takes this device's key off the server, then forgets the server here.
    func removeAccess() async {
        guard let c = client, let r = current else { return }
        let pub = publicKey
        busy = "Removing this device's key"
        let failed = await Task.detached { () -> String? in
            do { try c.removeKey(pub); return nil } catch { return error.localizedDescription }
        }.value
        busy = nil
        if let failed { problem = failed; return }
        forget(r.id)
    }

    // MARK: what the screens show

    var publicKey: String {
        var error: NSError?
        return ServerctlPublicKey(key, deviceName, &error)
    }

    var deviceName = "iPhone"
    var installCommand: String { ServerctlInstallCommand(publicKey) }

    /// Which way the connection goes.
    var route: String {
        guard let line = client?.line() else { return "" }
        if line.isEmpty { return "Connected the phone's normal way, which is through Bondtun while it is on: none of your lines got through on its own. Restarting Bondtun can cut this screen off; the server still finishes the job." }
        return "Connected over \(line.hasPrefix("pdp_ip") ? "cellular" : line == "en0" ? "Wi-Fi" : line), outside Bondtun."
    }
}

/// This device's key in the keychain: only with Face ID, Touch ID or the
/// passcode, never in a backup, gone if the passcode is removed.
enum DeviceKey {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.faxe.bondtun.server",
        kSecAttrAccount as String: "device-key",
    ]

    struct Problem: LocalizedError {
        let errorDescription: String?
    }

    /// The key, made the first time; `isNew` says so.
    static func unlock() async throws -> (pem: String, isNew: Bool) {
        let context = LAContext()
        var why: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &why) else {
            throw Problem(errorDescription: "Set a passcode on this device first: it protects the key to your server.")
        }
        _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock control of your server")
        return try await Task.detached { try load(context) }.value
    }

    private static func load(_ context: LAContext) throws -> (String, Bool) {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecUseAuthenticationContext as String] = context
        var out: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &out)
        if found == errSecSuccess, let data = out as? Data { return (String(decoding: data, as: UTF8.self), false) }
        guard found == errSecItemNotFound else { throw keychain(found) }

        var error: NSError?
        let pem = ServerctlNewKey("", &error)
        if let error { throw error }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .userPresence, nil) else { throw keychain(errSecParam) }
        var new = item
        new[kSecValueData as String] = Data(pem.utf8)
        new[kSecAttrAccessControl as String] = access
        new[kSecUseAuthenticationContext as String] = context
        let saved = SecItemAdd(new as CFDictionary, nil)
        guard saved == errSecSuccess else { throw keychain(saved) }
        return (pem, true)
    }

    private static func keychain(_ status: OSStatus) -> Problem {
        Problem(errorDescription: "The keychain didn't answer (\(status)). Try again.")
    }
}

/// The phone's own lines for the Go side: Wi-Fi, then cellular, then anything
/// else wired. A socket tied to one of them doesn't go into the tunnel.
final class PhoneLines: NSObject, ServerctlLinesProtocol, @unchecked Sendable {
    static let shared = PhoneLines()

    func list() -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return "" }
        defer { freeifaddrs(head) }
        var names: [String] = []
        var p = head
        while let i = p?.pointee {
            p = i.ifa_next
            let name = String(cString: i.ifa_name)
            guard let a = i.ifa_addr, i.ifa_flags & UInt32(IFF_UP) != 0, i.ifa_flags & UInt32(IFF_RUNNING) != 0,
                  a.pointee.sa_family == UInt8(AF_INET),
                  name.hasPrefix("en") || name.hasPrefix("pdp_ip"), !names.contains(name) else { continue }
            names.append(name)
        }
        func rank(_ n: String) -> Int { n == "en0" ? 0 : n.hasPrefix("pdp_ip") ? 1 : 2 }
        return names.sorted { (rank($0), $0) < (rank($1), $1) }.joined(separator: ",")
    }

    func bind(_ fd: Int, line: String?) -> Bool {
        guard let line else { return false }
        var index = if_nametoindex(line)
        guard index != 0 else { return false }
        let size = socklen_t(MemoryLayout<UInt32>.size)
        let v4 = setsockopt(Int32(fd), IPPROTO_IP, IP_BOUND_IF, &index, size) == 0
        let v6 = setsockopt(Int32(fd), IPPROTO_IPV6, IPV6_BOUND_IF, &index, size) == 0
        return v4 || v6
    }

    /// Lookups go through the tunnel while it is up, so a name's last known
    /// addresses are kept for when that doesn't answer.
    func resolve(_ line: String?, host: String?) -> String {
        guard let host, !host.isEmpty else { return "" }
        let saved = "bondtun.server.ip.\(host)"
        let done = DispatchSemaphore(value: 0)
        let found = LockedValue("")
        DispatchQueue.global().async {
            found.value = Self.lookup(host)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 4)
        let ips = found.value
        if !ips.isEmpty { UserDefaults.standard.set(ips, forKey: saved); return ips }
        return UserDefaults.standard.string(forKey: saved) ?? ""
    }

    private static func lookup(_ host: String) -> String {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0 else { return "" }
        defer { freeaddrinfo(res) }
        var ips: [String] = []
        var p = res
        while let a = p?.pointee {
            p = a.ai_next
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.ai_addr, a.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: buf)
                if !ips.contains(ip) { ips.append(ip) }
            }
        }
        // IPv4 first, like the tunnel
        return ips.sorted { !$0.contains(":") && $1.contains(":") }.joined(separator: ",")
    }
}
