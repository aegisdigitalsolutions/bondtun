// Bondtun: the two tiny DNS questions that tell whose internet a Wi-Fi is
// (wifi = auto): this network's public address (myip.opendns.com at
// OpenDNS), then that address's network owner (Team Cymru's origin.asn
// TXT record). An AT&T-owned Wi-Fi (the AT&T box or the AT&T hotspot) is
// capped, whatever its router's address. Pure byte work, no sockets.
import Foundation

enum DnsWire {
    static let typeA: UInt16 = 1
    static let typeTXT: UInt16 = 16

    /// AT&T's networks: 7018 AT&T Services (box), 20057 AT&T Mobility (hotspot).
    static let cappedASNs: Set<Int> = [7018, 20057]

    static func query(id: UInt16, name: String, type: UInt16) -> [UInt8] {
        var b: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            b.append(UInt8(bytes.count))
            b += bytes
        }
        b += [0, UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
        return b
    }

    /// Skips a (possibly compressed) name starting at `i`; nil if it runs off the end.
    private static func skipName(_ m: [UInt8], _ i: Int) -> Int? {
        var i = i
        while i < m.count {
            let len = Int(m[i])
            if len == 0 { return i + 1 }
            if len & 0xC0 == 0xC0 { return i + 2 <= m.count ? i + 2 : nil }
            i += 1 + len
        }
        return nil
    }

    /// The answers' data of `type` in a reply to question `id`.
    static func answers(_ m: [UInt8], id: UInt16, type: UInt16) -> [[UInt8]] {
        guard m.count >= 12, UInt16(m[0]) << 8 | UInt16(m[1]) == id, m[2] & 0x80 != 0, m[3] & 0x0F == 0 else { return [] }
        let qd = Int(m[4]) << 8 | Int(m[5]), an = Int(m[6]) << 8 | Int(m[7])
        var i = 12
        for _ in 0..<qd {
            guard let n = skipName(m, i), n + 4 <= m.count else { return [] }
            i = n + 4
        }
        var out: [[UInt8]] = []
        for _ in 0..<an {
            guard let n = skipName(m, i), n + 10 <= m.count else { break }
            let t = UInt16(m[n]) << 8 | UInt16(m[n + 1])
            let len = Int(m[n + 8]) << 8 | Int(m[n + 9])
            let start = n + 10
            guard start + len <= m.count else { break }
            if t == type { out.append(Array(m[start..<start + len])) }
            i = start + len
        }
        return out
    }

    static func ipv4(_ rdata: [UInt8]) -> String? {
        rdata.count == 4 ? rdata.map(String.init).joined(separator: ".") : nil
    }

    /// A TXT record's strings, joined.
    static func txt(_ rdata: [UInt8]) -> String {
        var s = "", i = 0
        while i < rdata.count {
            let len = Int(rdata[i])
            let end = min(rdata.count, i + 1 + len)
            s += String(decoding: rdata[(i + 1)..<end], as: UTF8.self)
            i = end
        }
        return s
    }

    /// "68.49.177.64.origin.asn.cymru.com" for 64.177.49.68.
    static func asnName(ip: String) -> String? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return parts.reversed().joined(separator: ".") + ".origin.asn.cymru.com"
    }

    /// "7018 | 12.0.0.0/9 | US | arin | " -> 7018 (the first of several owners).
    static func asn(fromTXT t: String) -> Int? {
        guard let first = t.split(separator: "|").first else { return nil }
        return first.split(separator: " ").compactMap { Int($0) }.first
    }
}
