// The links this device shares with your other devices, all at once: the Wi-Fi
// it joined, its own Personal Hotspot, and Bluetooth or a cable. RelayManager
// looks for sharing devices on every one of them and lends on every one.
import Foundation

enum LinkKind: String, Equatable {
    case wifi      // the Wi-Fi this device joined (en0)
    case hotspot   // its own Personal Hotspot (bridge100): devices that joined it, however they did
    case other     // another device's internet over Bluetooth, or a cable
    case aware     // straight to the other device over Wi-Fi Aware (AwareLines)

    var shown: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .hotspot: return "this hotspot"
        case .other: return "Bluetooth or cable"
        case .aware: return "Wi-Fi Aware"
        }
    }

    /// Lower is better, when one device can be reached over two links.
    var rank: Int {
        switch self {
        case .wifi, .hotspot: return 0
        case .aware: return 1
        case .other: return 2
        }
    }
}

/// One link. Addresses are in host order.
struct LocalLink: Equatable {
    let name: String
    let kind: LinkKind
    let ip: UInt32
    let mask: UInt32
    let index: UInt32
    /// Where the sharing device is asked: the relay's own port, or for Wi-Fi
    /// Aware the bridge that stands for it on 127.0.0.1.
    var port = UInt16(4600)   // BT_RELAY_PORT

    /// A link over Wi-Fi Aware, reached through its bridge.
    static func aware(_ name: String, port: UInt16) -> LocalLink {
        LocalLink(name: name, kind: .aware, ip: INADDR_LOOPBACK, mask: .max, index: if_nametoindex("lo0"), port: port)
    }

    func reaches(_ address: UInt32) -> Bool { address & mask == ip & mask }
}

enum LocalLinks {
    /// What an interface is, by name; nil for those no other device can reach
    /// this one on. iOS doesn't document what it calls Bluetooth internet, so
    /// that is known by what it is not.
    static func kind(of interface: String) -> LinkKind? {
        if interface == "en0" { return .wifi }
        if interface.hasPrefix("bridge") { return .hotspot }
        let not = ["pdp_ip", "lo", "utun", "ipsec", "ppp", "awdl", "llw", "nan", "ap", "anpi", "gif", "stf"]
        return not.contains { interface.hasPrefix($0) } ? nil : .other
    }

    /// The addresses to ask on `link`: every one of a small network, only the
    /// usual router of a large one, and of `peers` (your sharing devices) those
    /// on it. The Wi-Fi is asked for all peers, since its router may know the
    /// way. `own`: this device's addresses on all its links, never asked,
    /// except one that another device has on this very link: every iPhone's
    /// hotspot is 172.20.10.1.
    static func targets(on link: LocalLink, peers: [UInt32], own: [UInt32]) -> [UInt32] {
        if link.kind == .aware { return [link.ip] }   // the bridge: one device at its other end
        var out = peers.filter { link.reaches($0) || link.kind == .wifi }
        let hostBits = 32 - link.mask.nonzeroBitCount
        let net = link.ip & link.mask
        if hostBits >= 2 && hostBits <= 10 {
            for h in 1..<((UInt32(1) << UInt32(hostBits)) - 1) { out.append(net | h) }
        } else if hostBits > 10 {
            out.append(net | 1)
        }
        var seen = Set<UInt32>()
        return out.filter { $0 != link.ip && (link.reaches($0) || !own.contains($0)) && seen.insert($0).inserted }
    }

    /// The lines worth borrowing from an offer (bit 0 cellular, bit 1 Wi-Fi).
    /// The Wi-Fi of a device on this one's hotspot is this device's own
    /// cellular coming back.
    static func borrowable(_ mask: UInt8, on kind: LinkKind) -> UInt8 {
        kind == .hotspot ? mask & 1 : mask
    }

    /// Every link that is up now, the Wi-Fi first.
    static func current() -> [LocalLink] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var out: [LocalLink] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            let name = String(cString: ifa.ifa_name)
            guard let kind = Self.kind(of: name), (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
                  !out.contains(where: { $0.name == name }),
                  let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = ifa.ifa_netmask else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let index = if_nametoindex(name)
            guard index != 0, ip != 0 else { continue }
            out.append(LocalLink(name: name, kind: kind, ip: ip, mask: m, index: index))
        }
        return out.filter { $0.kind == .wifi } + out.filter { $0.kind != .wifi }
    }
}

/// One borrowed line can be reachable over two links. It is still one line, so
/// it is bonded once, and this says when it moves to the other link.
enum LinkChoice {
    /// No answer on the link in use for this long: use another one that answers.
    static let silentMs: UInt64 = 5000
    /// A better link must have been there this long first, so a line never
    /// follows one that comes and goes.
    static let settledMs: UInt64 = 10_000

    struct InUse {
        var rank: Int
        var answeredMs: UInt64   // its last answer, or when the line was added
    }
    struct Other {
        var rank: Int
        var firstMs: UInt64      // when the device was first heard on it
        var heardMs: UInt64      // and last
    }

    static func silent(_ a: InUse, now: UInt64) -> Bool { now > a.answeredMs + silentMs }

    static func moves(from a: InUse, to b: Other, now: UInt64) -> Bool {
        if silent(a, now: now) { return b.heardMs > a.answeredMs }
        return b.rank < a.rank && now <= b.heardMs + 12_000 && now >= b.firstMs + settledMs
    }
}

/// Rests a line's link after the line got no answer there, so the line isn't
/// put right back: with two links to a device that answers questions but not
/// the line, the line went back and forth every few seconds, and each time is
/// a new line to the server, which takes only so many per connection
/// (tools/engine-patches.sh 22). 20 s the first time, twice as long each time
/// it happens again soon, up to a minute. Two devices with one name look like
/// one device on two links, so this holds for them too.
struct LinkRest<Key: Hashable> {
    static var firstMs: UInt64 { 20_000 }
    static var longestMs: UInt64 { 60_000 }
    private var rests: [Key: (until: UInt64, wait: UInt64)] = [:]

    mutating func rest(_ key: Key, now: UInt64) {
        var wait = Self.firstMs
        if let last = rests[key], now < last.until + Self.longestMs { wait = min(last.wait * 2, Self.longestMs) }
        rests[key] = (now + wait, wait)
    }

    func allows(_ key: Key, now: UInt64) -> Bool { now >= rests[key]?.until ?? 0 }

    mutating func clear() { rests.removeAll() }
}
