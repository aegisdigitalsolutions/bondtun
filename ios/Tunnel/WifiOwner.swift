// Bondtun (wifi = auto): whose internet is this Wi-Fi? Two DNS questions
// sent out of the Wi-Fi itself (not the tunnel): this network's public
// address, then who owns it (DnsWire). Blocking: run it off the tick thread.
import Darwin
import Foundation

enum WifiOwner {
    /// The network owner's AS number behind interface `index`, or nil.
    static func asn(ifIndex index: UInt32) -> Int? {
        guard let ip = ask(index, server: "208.67.222.222", name: "myip.opendns.com", type: DnsWire.typeA)
                .compactMap(DnsWire.ipv4).first,
              let name = DnsWire.asnName(ip: ip) else { return nil }
        let txt = ask(index, server: "1.1.1.1", name: name, type: DnsWire.typeTXT).map(DnsWire.txt)
        return txt.compactMap(DnsWire.asn(fromTXT:)).first
    }

    private static func ask(_ index: UInt32, server: String, name: String, type: UInt16) -> [[UInt8]] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var idx = index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return [] }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(53).bigEndian
        inet_pton(AF_INET, server, &to.sin_addr)
        let id = UInt16.random(in: 1...UInt16.max)
        let q = DnsWire.query(id: id, name: name, type: type)
        for _ in 0..<2 {   // one retry: a lost UDP packet
            let sent = q.withUnsafeBytes { b in
                withUnsafePointer(to: &to) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == q.count else { return [] }
            var buf = [UInt8](repeating: 0, count: 1500)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 {
                let a = DnsWire.answers(Array(buf[0..<n]), id: id, type: type)
                if !a.isEmpty { return a }
            }
        }
        return []
    }
}
