// Bondtun rules inside the tunnel: "Go direct" ranges become routes that
// skip the tunnel, "Block" ranges are dropped before they reach the engine,
// and rule domains are resolved once when the tunnel starts.
import Foundation
import NetworkExtension

/// An IPv4 or IPv6 range.
struct IPRange: Equatable {
    let v6: Bool
    let bytes: [UInt8]   // 4 or 16, already masked
    let prefix: Int

    init?(cidr: String) {
        let t = cidr.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: "/", maxSplits: 1).map(String.init)
        guard let host = parts.first, !host.isEmpty else { return nil }
        if host.contains(":") {
            var a = in6_addr()
            guard inet_pton(AF_INET6, host, &a) == 1 else { return nil }
            let p = parts.count == 2 ? Int(parts[1]) : 128
            guard let p, (0...128).contains(p) else { return nil }
            self.init(v6: true, raw: withUnsafeBytes(of: a) { Array($0) }, prefix: p)
        } else {
            var a = in_addr()
            guard inet_pton(AF_INET, host, &a) == 1 else { return nil }
            let p = parts.count == 2 ? Int(parts[1]) : 32
            guard let p, (0...32).contains(p) else { return nil }
            self.init(v6: false, raw: withUnsafeBytes(of: a) { Array($0) }, prefix: p)
        }
    }

    init(v6: Bool, raw: [UInt8], prefix: Int) {
        var b = raw
        for i in 0..<b.count {
            let bitsHere = max(0, min(8, prefix - i * 8))
            let m: UInt8 = bitsHere == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - bitsHere))
            b[i] &= m
        }
        self.v6 = v6
        self.bytes = b
        self.prefix = prefix
    }

    var addressString: String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return bytes.withUnsafeBytes { raw in
            inet_ntop(v6 ? AF_INET6 : AF_INET, raw.baseAddress, &buf, socklen_t(buf.count)) == nil
                ? "" : String(cString: buf)
        }
    }

    var maskString: String {
        let m: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix)
        return "\((m >> 24) & 255).\((m >> 16) & 255).\((m >> 8) & 255).\(m & 255)"
    }

    func contains(_ addr: UnsafeRawBufferPointer, offset: Int) -> Bool {
        let full = prefix / 8
        for i in 0..<full where addr[offset + i] != bytes[i] { return false }
        let rem = prefix % 8
        if rem == 0 { return true }
        let m = UInt8(truncatingIfNeeded: 0xFF << (8 - rem))
        return addr[offset + full] & m == bytes[full]
    }
}

/// Drops packets to blocked ranges (tick thread only).
final class BlockFilter {
    private let v4: [IPRange]
    private let v6: [IPRange]
    private(set) var dropped: UInt64 = 0

    init(_ ranges: [IPRange]) {
        v4 = ranges.filter { !$0.v6 }
        v6 = ranges.filter { $0.v6 }
    }

    var isEmpty: Bool { v4.isEmpty && v6.isEmpty }

    func keep(_ packets: [Data]) -> [Data] {
        if isEmpty { return packets }
        var out: [Data] = []
        out.reserveCapacity(packets.count)
        for p in packets {
            if blocks(p) { dropped &+= 1 } else { out.append(p) }
        }
        return out
    }

    private func blocks(_ p: Data) -> Bool {
        p.withUnsafeBytes { raw -> Bool in
            guard raw.count >= 1 else { return false }
            let ver = raw[0] >> 4
            if ver == 4, raw.count >= 20 {
                return v4.contains { $0.contains(raw, offset: 16) }
            }
            if ver == 6, raw.count >= 40 {
                return v6.contains { $0.contains(raw, offset: 24) }
            }
            return false
        }
    }
}

enum BondtunRules {
    /// Resolves names (and their www. variant) to addresses, waiting at most
    /// `budget` seconds overall. Runs before the tunnel exists, so the
    /// lookups use the phone's normal network.
    static func resolve(_ names: [String], budget: TimeInterval = 4) -> (ranges: [IPRange], failed: [String]) {
        var all = Set<String>()
        for n in names {
            let t = n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !t.isEmpty else { continue }
            all.insert(t)
            if !t.hasPrefix("www.") { all.insert("www." + t) }
        }
        let lock = NSLock()
        var found: [IPRange] = []
        var answered = Set<String>()
        let group = DispatchGroup()
        for name in all {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var res: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(name, nil, &hints, &res) == 0 else { return }
                defer { freeaddrinfo(res) }
                var local: [IPRange] = []
                var p = res
                while let ai = p {
                    if let sa = ai.pointee.ai_addr {
                        if ai.pointee.ai_family == AF_INET {
                            let b = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { s in
                                withUnsafeBytes(of: s.pointee.sin_addr) { Array($0) }
                            }
                            local.append(IPRange(v6: false, raw: b, prefix: 32))
                        } else if ai.pointee.ai_family == AF_INET6 {
                            let b = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s in
                                withUnsafeBytes(of: s.pointee.sin6_addr) { Array($0) }
                            }
                            local.append(IPRange(v6: true, raw: b, prefix: 128))
                        }
                    }
                    p = ai.pointee.ai_next
                }
                lock.lock()
                for r in local where !found.contains(r) { found.append(r) }
                answered.insert(name)
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + budget)
        lock.lock()
        defer { lock.unlock() }
        let failed = names.filter { n in
            let t = n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !t.isEmpty && !answered.contains(t) && !answered.contains("www." + t)
        }
        return (found, failed)
    }

    /// Ranges -> routes that skip the tunnel.
    static func routes(_ ranges: [IPRange]) -> (v4: [NEIPv4Route], v6: [NEIPv6Route]) {
        var v4: [NEIPv4Route] = []
        var v6: [NEIPv6Route] = []
        for r in ranges {
            if r.v6 {
                v6.append(NEIPv6Route(destinationAddress: r.addressString,
                                      networkPrefixLength: NSNumber(value: r.prefix)))
            } else {
                v4.append(NEIPv4Route(destinationAddress: r.addressString, subnetMask: r.maskString))
            }
        }
        return (v4, v6)
    }
}
