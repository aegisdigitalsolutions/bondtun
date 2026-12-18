// Bondtun additions shared by the app and the tunnel extension: Bondtun's own
// provider-configuration keys (next to the engine's) and the extra live data
// the extension reports (lines with delay, shared lines, sharing status).
import Foundation

/// Settings the extension needs beyond the engine's own sections.
struct BondtunTunnelConfig: Equatable, ProviderConfigSection {
    /// IPv4/IPv6 ranges that skip the exit server (rules: Go direct).
    var directCIDRs: [String] = []
    /// Names resolved at connect time; their addresses skip the exit server.
    var directDomains: [String] = []
    /// Ranges / names whose traffic is dropped (rules: Block).
    var rejectCIDRs: [String] = []
    var rejectDomains: [String] = []
    /// DNS servers the phone uses while connected.
    var dns: [String] = ["1.1.1.1", "1.0.0.1"]
    /// Devices with the same team key can use each other's lines.
    var teamKey: String = ""
    /// Use lines other devices share (the S26, another iPhone...).
    var borrowLines: Bool = true
    /// Lane mode ([Lines] wifi = lane): borrow only lenders' cellular, never a
    /// lender's Wi-Fi uplink (it is the same capped box this Wi-Fi is on).
    var borrowCellOnly: Bool = false
    /// [Lines] wifi = auto: lane mode only while the Wi-Fi is a capped one.
    var wifiAuto: Bool = false
    /// Router addresses of capped Wi-Fi networks ([Lines] capped-gateways).
    var cappedGateways: [String] = []
    /// Share this device's cellular line with my other devices.
    var shareCellular: Bool = false
    /// Extra addresses to look for sharing devices at (besides the local network scan).
    var peers: [String] = []
    /// Name other devices see for this one.
    var deviceName: String = "iPhone"
    /// Largest packet the lines carry (0 = engine default, 1400).
    var pathMTU: Int = 0
    /// Borrowed lines only carry traffic when this device's own lines fail.
    var borrowedAsBackup: Bool = false
    /// A borrowed line this slow (ms), and 3× the best other line, is benched
    /// for a while (LagBench). 0 = never.
    var borrowedLagLimitMs: Int = 1000
    /// Kill switch hint passed to the engine.
    var killSwitch: Bool = false

    private enum Key {
        static let directCIDRs = "bt.directCIDRs", directDomains = "bt.directDomains"
        static let rejectCIDRs = "bt.rejectCIDRs", rejectDomains = "bt.rejectDomains"
        static let dns = "bt.dns", teamKey = "bt.teamKey", borrow = "bt.borrowLines"
        static let share = "bt.shareCellular", peers = "bt.peers", name = "bt.deviceName"
        static let mtu = "bt.pathMTU", borrowedBackup = "bt.borrowedAsBackup"
        static let killSwitch = "bt.killSwitch", lagLimit = "bt.borrowedLagLimitMs"
        static let cellOnly = "bt.borrowCellOnly", wifiAuto = "bt.wifiAuto", capped = "bt.cappedGateways"
    }

    init() {}

    init(providerConfiguration d: [String: Any]?) {
        func strings(_ k: String) -> [String] { (d?[k] as? [String]) ?? [] }
        func bool(_ k: String, _ def: Bool) -> Bool { (d?[k] as? NSNumber)?.boolValue ?? def }
        directCIDRs = strings(Key.directCIDRs)
        directDomains = strings(Key.directDomains)
        rejectCIDRs = strings(Key.rejectCIDRs)
        rejectDomains = strings(Key.rejectDomains)
        let dnsList = strings(Key.dns)
        dns = dnsList.isEmpty ? ["1.1.1.1", "1.0.0.1"] : dnsList
        teamKey = (d?[Key.teamKey] as? String) ?? ""
        borrowLines = bool(Key.borrow, true)
        borrowCellOnly = bool(Key.cellOnly, false)
        wifiAuto = bool(Key.wifiAuto, false)
        cappedGateways = strings(Key.capped)
        shareCellular = bool(Key.share, false)
        peers = strings(Key.peers)
        deviceName = (d?[Key.name] as? String) ?? "iPhone"
        pathMTU = (d?[Key.mtu] as? NSNumber)?.intValue ?? 0
        borrowedAsBackup = bool(Key.borrowedBackup, false)
        killSwitch = bool(Key.killSwitch, false)
        borrowedLagLimitMs = (d?[Key.lagLimit] as? NSNumber)?.intValue ?? 1000
    }

    func merged(into d: inout [String: Any]) {
        d[Key.directCIDRs] = directCIDRs
        d[Key.directDomains] = directDomains
        d[Key.rejectCIDRs] = rejectCIDRs
        d[Key.rejectDomains] = rejectDomains
        d[Key.dns] = dns
        d[Key.teamKey] = teamKey
        d[Key.borrow] = NSNumber(value: borrowLines)
        d[Key.cellOnly] = NSNumber(value: borrowCellOnly)
        d[Key.wifiAuto] = NSNumber(value: wifiAuto)
        d[Key.capped] = cappedGateways
        d[Key.share] = NSNumber(value: shareCellular)
        d[Key.peers] = peers
        d[Key.name] = deviceName
        d[Key.mtu] = NSNumber(value: pathMTU)
        d[Key.borrowedBackup] = NSNumber(value: borrowedAsBackup)
        d[Key.killSwitch] = NSNumber(value: killSwitch)
        d[Key.lagLimit] = NSNumber(value: borrowedLagLimitMs)
    }

    /// First 8 bytes of SHA-256("bondtun-relay|" + team key): the lender's
    /// access token (relay/bt_relay.h). Empty key = sharing off.
    var relayToken: [UInt8]? {
        let k = teamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return nil }
        return Array(SHA256Small.hash(Array("bondtun-relay|\(k)".utf8)).prefix(8))
    }
}

/// One line as the dashboard shows it.
struct LineSnapshot: Codable, Equatable {
    let name: String          // "Wi-Fi", "Cellular", "S26 · cellular"...
    let kind: String          // "wifi" | "cellular" | "shared"
    let status: Int32         // mqvpn_path_status_t raw value
    let srttMs: Int32
    let txBytes: UInt64
    let rxBytes: UInt64
    /// The engine's handle for this line: one per line, unlike the name (two
    /// devices can lend lines with the same name). nil from a tunnel built
    /// before it was sent.
    var handle: Int64? = nil
}

/// A device on the local network that offers its lines.
struct LenderSnapshot: Codable, Equatable {
    let name: String
    let address: String
    let lines: [String]       // "cellular", "wi-fi"
    let linesInUse: Int
    let refusedKey: Bool      // it answered, but with a different team key
}

/// This device lending its own cellular line.
struct SharingSnapshot: Codable, Equatable {
    let on: Bool
    let cellularReady: Bool
    let devices: UInt64
    let upBytes: UInt64
    let downBytes: UInt64
    let refusedKeys: UInt64
}

/// Extra data riding along with the engine's TunnelSnapshot.
struct BondtunExtras: Codable, Equatable {
    var lines: [LineSnapshot] = []
    var lenders: [LenderSnapshot] = []
    var sharing: SharingSnapshot?
    var directRoutes: Int = 0
    var blockedPackets: UInt64 = 0
    var resolveNote: String?
    /// The tunnel's memory now and at most (MB), and the memory guard's waits.
    var memoryMB: Double?
    var memoryPeakMB: Double?
    var guardPauses: Int?
    /// The most memory iOS lets the tunnel use (MB), measured at start.
    var memoryLimitMB: Double?
    /// The upload budget (limit / follow-%) and what the server confirmed lately, Mbit/s; nil while off.
    var uploadBudgetMbps: Double?
    var uploadConfirmedMbps: Double?
    /// The super network, filled by the extension's hello loop (so it keeps
    /// going while the app is backgrounded): every device signed in to your
    /// server, and this device's own id in that list.
    var network: [NetDevice] = []
    var networkSelfID: String?
}

/// Minimal SHA-256 (FIPS 180-4) so the app and the extension compute the
/// relay token the same way without pulling in another framework.
enum SHA256Small {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                           0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var m = message
        let bitLen = UInt64(message.count) * 8
        m.append(0x80)
        while m.count % 64 != 56 { m.append(0) }
        for i in (0..<8).reversed() { m.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xff)) }
        var w = [UInt32](repeating: 0, count: 64)
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: m.count, by: 64) {
            for i in 0..<16 {
                let b = chunk + i * 4
                w[i] = UInt32(m[b]) << 24 | UInt32(m[b + 1]) << 16 | UInt32(m[b + 2]) << 8 | UInt32(m[b + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        var out: [UInt8] = []
        for v in h { out += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        return out
    }
}

/// Is the Wi-Fi this device is on a capped one (wifi = auto)? Its router's
/// address is in the list, or the user turned on Low Data Mode for it.
/// Shared by PathBinder (no Wi-Fi line) and RelayManager (borrow cellular only).
final class CappedWifi {
    private let lock = NSLock()
    private var capped = false
    private var gateway: String?

    static func matches(gateways: [String], lowDataMode: Bool, list: [String]) -> Bool {
        if lowDataMode { return true }
        let wanted = Set(list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        return gateways.contains { wanted.contains($0) }
    }

    /// The whole call: AT&T-owned internet (owner, from WifiOwner), or a
    /// capped router / Low Data Mode. Jeff's rule: such a Wi-Fi carries no bulk.
    static func decide(owner: Bool?, gateways: [String], lowDataMode: Bool, list: [String]) -> Bool {
        owner == true || matches(gateways: gateways, lowDataMode: lowDataMode, list: list)
    }

    var isCapped: Bool { lock.lock(); defer { lock.unlock() }; return capped }

    // Who owns each Wi-Fi's internet (by its router address): AT&T or not,
    // learned once per network (WifiOwner) and kept 10 minutes.
    private var owners: [String: (capped: Bool, at: Date)] = [:]
    private var asking: [String: Date] = [:]

    /// true / false once known, nil while not known yet.
    func ownerCapped(_ gateway: String) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard let o = owners[gateway], Date().timeIntervalSince(o.at) < 600 else { return nil }
        return o.capped
    }

    /// True when the caller should ask now (not asked in the last 30 s).
    func claimLookup(_ gateway: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let t = asking[gateway], Date().timeIntervalSince(t) < 30 { return false }
        asking[gateway] = Date()
        return true
    }

    /// The answer (nil: no answer, ask again later).
    func setOwner(_ gateway: String, capped: Bool?) {
        lock.lock(); defer { lock.unlock() }
        if let capped { owners[gateway] = (capped, Date()) }
    }

    /// Records the latest look at the Wi-Fi; true when the answer changed.
    @discardableResult
    func update(capped now: Bool, gateway gw: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let changed = now != capped || gw != gateway
        capped = now
        gateway = gw
        return changed
    }
}
