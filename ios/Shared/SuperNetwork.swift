// The super network (Ponte style), shared by the app and the tunnel.
//
// Every device signed in with the server link says hello to your server's
// agent (tools/bondtun-agent.py, POST /v1/network, through the tunnel) and gets
// the list of your devices back: each one's name, its address in the tunnel
// (every other device reaches it there, on any network), its local networks
// and lines, and whether it shares them. The app sends the tunnel the local
// addresses of the devices that share, so it asks them for lines directly
// instead of only searching its own Wi-Fi subnet.
import Foundation

/// The app → tunnel message: local addresses of your devices that share lines.
struct NetworkPeersMessage: Codable, Equatable {
    var addresses: [String]

    /// Under its own key, so it never passes for a test or a snapshot request, nor one for it.
    private struct Wire: Codable { let bondtunNetworkPeers: NetworkPeersMessage }

    func encode() -> Data { (try? JSONEncoder().encode(Wire(bondtunNetworkPeers: self))) ?? Data() }

    static func decode(_ data: Data) -> NetworkPeersMessage? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(Wire.self, from: data))?.bondtunNetworkPeers
    }
}

/// One local network of this device, as the hub keeps it.
struct NetLan: Codable, Equatable, Hashable {
    let ip: String
    let prefix: Int
    var iface: String? = nil

    enum CodingKeys: String, CodingKey { case ip, prefix, iface = "if" }
}

/// One device of the super network, as the hub sends it.
struct NetDevice: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    var platform: String = "other"
    /// Its address in the tunnel: every other device reaches it there.
    var ip: String = ""
    var online: Bool = false
    /// Seconds since its last hello.
    var seen: Int = 0
    var lan: [NetLan] = []
    var lines: [String] = []
    var sharing: Bool = false
}

/// What this device tells the hub.
struct NetHello: Encodable {
    let id: String
    let name: String
    let platform: String
    let lan: [NetLan]
    let lines: [String]
    let sharing: Bool
}

enum SuperNetwork {
    /// Local addresses of the other devices that share their lines and said
    /// hello lately: where to ask for lines.
    static func lenderAddresses(_ devices: [NetDevice], me: String) -> [String] {
        var seen = Set<String>()
        return devices.filter { $0.id != me && $0.sharing && $0.online }
            .flatMap { $0.lan.map(\.ip) }
            .filter { seen.insert($0).inserted }
    }

    /// "255.255.255.0" → 24; nil for a mask that isn't one.
    static func prefixLength(netmask: UInt32) -> Int? {
        let ones = netmask.nonzeroBitCount
        let expected: UInt32 = ones == 0 ? 0 : ~UInt32(0) << UInt32(32 - ones)
        return netmask == expected ? ones : nil
    }

    /// This device's local networks: Wi-Fi (en0) and its Personal Hotspot
    /// (bridge100). Not cellular, nor the tunnel: no other device reaches it there.
    static func localNetworks() -> [NetLan] {
        var out: [NetLan] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            let name = String(cString: ifa.ifa_name)
            guard name == "en0" || name.hasPrefix("bridge"),
                  (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
                  let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = ifa.ifa_netmask else { continue }
            let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var copy = a
            guard inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil,
                  let prefix = prefixLength(netmask: UInt32(bigEndian: m)) else { continue }
            out.append(NetLan(ip: String(cString: buf), prefix: prefix, iface: name))
        }
        return out
    }
}
