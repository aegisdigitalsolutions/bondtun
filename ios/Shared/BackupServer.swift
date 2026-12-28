// The backup server (profile backup-location, and auto-switch, which is off
// until you turn it on): a second server the tunnel may go to by itself when
// the one in use doesn't answer. It stays there until you go back, or until
// the backup stops answering too. Pure Foundation: the profile tests run it.
import Foundation

/// The backup server as the tunnel gets it; there only while auto-switch is on.
struct BackupServerSettings: Equatable, ProviderConfigSection {
    var name: String
    /// Its key stays out of here, like the main server's: the provider reads
    /// it from the keychain by keyRef.
    var server: ServerSettings
    /// PSKStore reference, added when the VPN configuration is saved.
    var keyRef: Data? = nil

    private enum Key { static let section = "backupServer", name = "name", keyRef = "keyRef" }

    init(name: String, server: ServerSettings) {
        self.name = name
        self.server = server
    }

    init?(providerConfiguration d: [String: Any]?) {
        guard let s = d?[Key.section] as? [String: Any],
              let server = ServerSettings(providerConfiguration: s, authKey: "") else { return nil }
        self.init(name: (s[Key.name] as? String) ?? server.host, server: server)
        keyRef = s[Key.keyRef] as? Data
    }

    func merged(into d: inout [String: Any]) {
        var s = server.toProviderConfiguration()
        s[Key.name] = name
        if let keyRef { s[Key.keyRef] = keyRef }
        d[Key.section] = s
    }
}

/// When to go to the other server. Times in ms; one thread.
struct ServerSwitch {
    /// How long a server gets to answer. Each line gets 5 s of it, so two
    /// lines are tried before the server takes the blame.
    static let firstWaitMs: UInt64 = 20_000
    /// With both down the two take turns, less and less often.
    static let maxWaitMs: UInt64 = 60_000

    private(set) var onBackup = false
    private var waitingSince: UInt64?
    private var waitMs = Self.firstWaitMs
    private var refused: Set<Bool> = []   // by onBackup

    /// The other server hasn't turned this device away since the last connection.
    var canSwitch: Bool { !refused.contains(!onBackup) }

    /// Once a second. waiting: no connection, starting or reconnecting;
    /// hasLine: this device has a line up (without one, no server answers).
    /// True: time to try the other server.
    mutating func isDue(now: UInt64, waiting: Bool, hasLine: Bool) -> Bool {
        guard waiting else {
            waitingSince = nil
            waitMs = Self.firstWaitMs
            refused = []
            return false
        }
        guard hasLine else {
            waitingSince = nil
            return false
        }
        guard let since = waitingSince else {
            waitingSince = now
            return false
        }
        return canSwitch && now >= since + waitMs
    }

    /// The server in use turned this device away (its key or certificate is
    /// wrong): it isn't tried again before the next connection.
    mutating func wasRefused() { refused.insert(onBackup) }

    /// The tunnel is now trying the other server.
    mutating func switched(now: UInt64) {
        if waitingSince != nil { waitMs = min(waitMs * 2, Self.maxWaitMs) }
        onBackup.toggle()
        waitingSince = now
    }
}
