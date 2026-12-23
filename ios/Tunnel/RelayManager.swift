// Bondtun line sharing inside the tunnel extension (relay/bt_relay.h):
//
//  * Borrow: finds devices on the local network that share their lines (the
//    S26 running Bondtun Share, another iPhone running Bondtun) by probing
//    the Wi-Fi subnet, and adds one engine path per shared line. Those paths
//    send to the sharing device, which forwards to the exit server out of
//    its own line.
//  * Share: when turned on, this device lends its cellular line to the
//    others the same way.
//
// THREADING: everything except the socket read handlers runs on the engine's
// tick thread (engine.perform), like PathBinder.
import Foundation
import Network

final class RelayManager {
    private struct Lender {
        var name: String
        var address: UInt32          // host order
        var mask: UInt8
        var lastSeen: UInt64
        var refusedKey: Bool
    }
    private struct Slot {
        var handle: mqvpn_path_handle_t
        var fd: Int32
        var source: PathReadSource
        var created: UInt64
        var lastHello: UInt64
        var label: String
    }
    private struct Key: Hashable { let address: UInt32; let uplink: UInt8 }

    private let engine: MqvpnEngine
    private let config: BondtunTunnelConfig
    private let token: [UInt8]?
    private let backup: Bool
    private let queue = DispatchQueue(label: "bondtun.relay")
    private let fence = DispatchGroup()

    private var lenders: [UInt32: Lender] = [:]
    /// The super network: local addresses of your devices that share lines,
    /// worked out from the device list the hello loop fetches. Asked directly,
    /// on any subnet your Wi-Fi reaches, besides the search of its own subnet.
    private var networkPeers: [UInt32] = []
    /// The whole device list and our own id, for the snapshot the app shows.
    private(set) var networkDevices: [NetDevice] = []
    private var networkSelfID: String?
    /// Line display names from the last snapshot, for the hello. Written on
    /// the tick thread (extras, every second), read by the hello loop on
    /// its own thread.
    private let lineNames = LockedValue<[String]>([])
    var lastLineNames: [String] { lineNames.value }
    private var slots: [Key: Slot] = [:]
    private var cooldown: [Key: UInt64] = [:]
    /// Borrowed lines benched for lag (LagBench), kept across drops so a line
    /// that keeps going bad stays out longer each time.
    private var lagBench: [Key: LagBench] = [:]
    private var probeFD: Int32 = -1
    private var probeSource: DispatchSourceRead?
    private var lan: (ip: UInt32, mask: UInt32, index: UInt32)?
    private var timer: Timer?
    private var started: UInt64 = 0
    private var lastProbe: UInt64 = 0
    private var lastLanCheck: UInt64 = 0
    private var stopped = false

    // sharing (this device lends its cellular)
    private var lender: OpaquePointer?
    private var lenderFD: Int32 = -1
    private var lenderCellIndex: Int32 = 0

    /// The Wi-Fi's router (PathBinder.wifiGateway), set by the provider. Tick thread.
    var wifiGateway: (() -> UInt32?)?

    init(engine: MqvpnEngine, config: BondtunTunnelConfig, borrowedAsBackup: Bool) {
        self.engine = engine
        self.config = config
        self.token = config.relayToken
        self.backup = borrowedAsBackup || config.borrowedAsBackup
    }

    private static func nowMs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }

    /// Starts discovery / sharing. Call once, any thread.
    func start() {
        guard token != nil else { return }   // no team key: nothing to share or borrow
        engine.perform { [weak self] in
            guard let self, !self.stopped else { return }
            self.started = Self.nowMs()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.current.add(t, forMode: .default)
            self.timer = t
            self.tick()
        }
    }

    /// Removes every borrowed line, stops sharing, then calls completion on the
    /// tick thread once every relay socket is closed and released. Tick thread.
    func stop(completion: @escaping () -> Void) {
        stopped = true
        timer?.invalidate()
        timer = nil
        for key in Array(slots.keys) { removeSlot(key) }
        probeSource?.cancel()
        probeSource = nil
        stopLending()
        fence.notify(queue: queue) { [engine] in engine.perform(completion) }
    }

    // MARK: periodic work (tick thread)

    private func tick() {
        guard !stopped, let token else { return }
        let now = Self.nowMs()
        if now - lastLanCheck >= 3000 || lan == nil {
            lastLanCheck = now
            refreshLan()
            if config.shareCellular { refreshLending() }
        }
        guard config.borrowLines, engine.canAddPaths else { return }
        // probe: every 2 s for the first 20 s, then every 10 s
        let every: UInt64 = (now - started < 20_000) ? 2000 : 10_000
        if now - lastProbe >= every, probeFD >= 0 {
            lastProbe = now
            probe(token: token)
        }
        // keep lines alive, drop dead ones
        let infos = config.borrowedLagLimitMs > 0 ? engine.pathInfos() : []
        for (key, slot) in slots {
            if now - slot.lastHello >= 2000 {
                engine.helloRelay(slot.handle)
                slots[key]?.lastHello = now
            }
            guard let st = engine.relayStatus(slot.handle) else { continue }
            let age = now - slot.created
            if st.last_status == Int32(BT_ACK_BADTOKEN) {
                lenders[key.address]?.refusedKey = true
                dropSlot(key, why: "wrong team key")
            } else if st.last_status == Int32(BT_ACK_DOWN) {
                dropSlot(key, why: "line not connected on the sharing device")
            } else if age > 15_000 && (st.acked_ms == 0 || now > st.acked_ms + 15_000) {
                dropSlot(key, why: "no answer from the sharing device")
            } else if engine.sendRefusedMs(slot.handle) >= PathBinder.refusedDropMs {
                // The phone refuses every send to the sharing device: the
                // engine keeps this line's waiting data on it until it's gone.
                dropSlot(key, why: "sends refused")
            } else if key.address == wifiGateway?() {
                // On this lender's own hotspot the Wi-Fi rides the very same
                // cellular: no other line to move to without hotspot data.
                lagBench[key] = nil
            } else if let d = Self.delays(of: slot.handle, in: infos) {
                let (srtt, best) = d
                var bench = lagBench[key] ?? LagBench(limitMs: config.borrowedLagLimitMs)
                if bench.check(now: now, age: age, srttMs: srtt, bestOtherMs: best, wifiMs: Self.wifiDelay(in: infos)) {
                    let wait = bench.benched(at: now)
                    lagBench[key] = bench
                    log.notice("[relay] removing \(slot.label, privacy: .public): laggy, \(srtt) ms against \(best ?? 0) ms on the best other line; back in \(wait / 1000) s")
                    removeSlot(key)
                    cooldown[key] = now + wait
                } else {
                    lagBench[key] = bench
                }
            }
        }
        // forget devices that stopped answering probes
        for (addr, l) in lenders where now > l.lastSeen + 35_000 {
            for key in slots.keys where key.address == addr { dropSlot(key, why: "device gone") }
            lenders.removeValue(forKey: addr)
        }
    }

    /// A borrowed line's delay, and the smallest delay among the other lines
    /// carrying traffic (nil: none), from the engine's path list.
    static func delays(of handle: mqvpn_path_handle_t, in infos: [mqvpn_path_info_t]) -> (Int, Int?)? {
        guard let mine = infos.first(where: { $0.handle == handle }), mine.srtt_ms > 0 else { return nil }
        let others = infos.filter {
            $0.handle != handle && $0.srtt_ms > 0 &&
            ($0.status == MQVPN_PATH_ACTIVE || $0.status == MQVPN_PATH_DEGRADED)
        }
        return (Int(mine.srtt_ms), others.map { Int($0.srtt_ms) }.min())
    }

    /// This phone's own Wi-Fi line's delay (PathBinder names it after its
    /// interface, en0), nil when there is none or it has no estimate yet.
    static func wifiDelay(in infos: [mqvpn_path_info_t]) -> Int? {
        for p in infos where p.srtt_ms > 0 && p.status != MQVPN_PATH_CLOSED {
            let name = withUnsafeBytes(of: p.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            if name == "en0" { return Int(p.srtt_ms) }
        }
        return nil
    }

    /// PathBinder asks (tick thread): is the Wi-Fi whose router is `gateway`
    /// a lender's hotspot, with that lender's cellular line answering?
    func holdsWifi(gateway: UInt32) -> Bool {
        let now = Self.nowMs()
        let borrowed: [LenderHotspot.Borrowed] = slots.compactMap { key, slot in
            guard let st = engine.relayStatus(slot.handle) else { return nil }
            return LenderHotspot.Borrowed(address: key.address, cellular: key.uplink == UInt8(BT_UPLINK_CELL),
                                          ackedMs: st.acked_ms)
        }
        return LenderHotspot.holdsWifi(gateway: gateway, borrowed: borrowed, now: now)
    }

    private func dropSlot(_ key: Key, why: String) {
        log.notice("[relay] removing \(self.slots[key]?.label ?? "?", privacy: .public): \(why, privacy: .public)")
        removeSlot(key)
        cooldown[key] = Self.nowMs() + 20_000
    }

    private func removeSlot(_ key: Key) {
        guard let slot = slots.removeValue(forKey: key) else { return }
        engine.removePath(slot.handle)
        slot.source.cancel()   // closes the fd, then reports the release on the tick thread
    }

    // MARK: local network

    private func refreshLan() {
        let now = Self.lanInfo("en0")
        let changed = now?.ip != lan?.ip || now?.index != lan?.index
        if changed {
            for key in Array(slots.keys) { removeSlot(key) }
            lenders.removeAll()
            probeSource?.cancel()
            probeSource = nil
            probeFD = -1
            lan = now
            if let l = now, config.borrowLines, let fd = Self.lanSocket(index: l.index, port: 0) {
                probeFD = fd
                let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                src.setEventHandler { [weak self] in
                    src.suspend()
                    guard let self else { return }
                    let ok = self.engine.perform {
                        defer { src.resume() }
                        self.readOffers(fd)
                    }
                    if !ok { src.resume() }
                }
                src.setCancelHandler { close(fd) }
                src.resume()
                probeSource = src
            }
            if config.shareCellular { stopLending() }
        }
    }

    /// From the hello loop (engine thread): the whole device list and our own
    /// id. Keeps the list for the snapshot and points probing at the sharing
    /// devices' local addresses.
    func setNetwork(_ devices: [NetDevice], me: String) {
        networkDevices = devices
        networkSelfID = me
        setNetworkPeers(SuperNetwork.lenderAddresses(devices, me: me))
    }

    /// Where your devices that share lines are (engine thread).
    func setNetworkPeers(_ addresses: [String]) {
        var out: [UInt32] = []
        for p in addresses {
            var a = in_addr()
            if inet_pton(AF_INET, p.trimmingCharacters(in: .whitespaces), &a) == 1 {
                out.append(UInt32(bigEndian: a.s_addr))
            }
        }
        guard out != networkPeers else { return }
        networkPeers = out
        lastProbe = 0   // ask them now
        log.notice("[relay] super network: \(out.count, privacy: .public) sharing device address(es)")
    }

    private func probe(token: [UInt8]) {
        guard let l = lan else { return }
        var targets: [UInt32] = networkPeers
        for p in config.peers {
            var a = in_addr()
            if inet_pton(AF_INET, p.trimmingCharacters(in: .whitespaces), &a) == 1 {
                targets.append(UInt32(bigEndian: a.s_addr))
            }
        }
        let hostBits = 32 - l.mask.nonzeroBitCount
        let net = l.ip & l.mask
        if hostBits >= 2 && hostBits <= 10 {
            let count = (UInt32(1) << UInt32(hostBits)) - 1
            for h in 1..<count { targets.append(net | h) }
        } else {
            targets.append(net | 1)   // large network: try the usual gateway only
        }
        token.withUnsafeBufferPointer { tok in
            for t in targets where t != l.ip {
                var sa = Self.sockaddrIn(t, UInt16(BT_RELAY_PORT))
                _ = withUnsafePointer(to: &sa) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bt_relay_probe_send(probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size), tok.baseAddress)
                    }
                }
            }
        }
    }

    private func readOffers(_ fd: Int32) {
        guard !stopped, fd == probeFD else { return }
        let cap = 256
        var buf = [UInt8](repeating: 0, count: cap)
        for _ in 0..<64 {
            var from = sockaddr_in()
            var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, cap, 0, $0, &flen)
                }
            }
            if n <= 0 { break }
            var mask: UInt8 = 0
            let nameCap = 40
            var name = [CChar](repeating: 0, count: nameCap)
            guard bt_relay_parse_offer(buf, n, &mask, &name, nameCap) == 1 else { continue }
            let addr = UInt32(bigEndian: from.sin_addr.s_addr)
            let shown = String(cString: name)
            var l = lenders[addr] ?? Lender(name: shown, address: addr, mask: mask, lastSeen: 0, refusedKey: false)
            l.name = shown.isEmpty ? Self.ipString(addr) : shown
            l.mask = mask
            l.lastSeen = Self.nowMs()
            lenders[addr] = l
            for u in 0..<UInt8(BT_UPLINKS) where mask & (1 << u) != 0 { ensureSlot(addr, uplink: u, name: l.name) }
        }
    }

    private func ensureSlot(_ addr: UInt32, uplink: UInt8, name: String) {
        let key = Key(address: addr, uplink: uplink)
        guard slots[key] == nil, let lan, let token, engine.canAddPaths else { return }
        if let until = cooldown[key], Self.nowMs() < until { return }
        let label = Self.pathLabel(name, uplink)
        // the same lender answering at a second address is the same line: one path, not two
        if slots.values.contains(where: { $0.label == label }) { return }
        guard let fd = Self.lanSocket(index: lan.index, port: 0) else { return }
        var desc = mqvpn_path_desc_t()
        desc.struct_size = UInt32(MemoryLayout<mqvpn_path_desc_t>.size)
        withUnsafeMutableBytes(of: &desc.iface) { dst in
            label.utf8CString.withUnsafeBytes { src in dst.copyBytes(from: src.prefix(dst.count - 1)) }
        }
        var lalen = socklen_t(128)
        withUnsafeMutableBytes(of: &desc.local_addr) { la in
            _ = getsockname(fd, la.baseAddress!.assumingMemoryBound(to: sockaddr.self), &lalen)
        }
        desc.local_addr_len = UInt32(lalen)
        if backup { desc.flags |= 1 }   // MQVPN_PATH_FLAG_BACKUP
        var relay = sockaddr_storage()
        var sin = Self.sockaddrIn(addr, UInt16(BT_RELAY_PORT))
        withUnsafeMutableBytes(of: &relay) { dst in
            withUnsafeBytes(of: &sin) { src in dst.copyBytes(from: src) }
        }
        let (handle, outcome) = engine.addRelayPath(fd, relay: relay,
                                                    relayLen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                                    uplink: uplink, token: token, desc: &desc)
        guard handle >= 0 else {
            log.error("[relay] add_path failed for \(label, privacy: .public)")
            close(fd)
            cooldown[key] = Self.nowMs() + 20_000
            return
        }
        let source = PathReadSource(
            fd: fd, queue: queue, fence: fence,
            hop: { [engine] in engine.perform($0) },
            drain: { [engine] in engine.drainRelay(handle) },
            released: { [engine] in engine.relayReleased(handle) })
        source.resume()
        let now = Self.nowMs()
        slots[key] = Slot(handle: handle, fd: fd, source: source, created: now, lastHello: now, label: label)
        log.notice("[relay] added \(label, privacy: .public) handle=\(handle) outcome=\(outcome.rawValue)")
    }

    // MARK: sharing this device's cellular

    private func refreshLending() {
        guard config.shareCellular, let token, let lan else { stopLending(); return }
        let cell = Self.cellularIndex()
        if lender == nil {
            guard let fd = Self.lanSocket(index: lan.index, port: UInt16(BT_RELAY_PORT)) else { return }
            var o = bt_lender_opts_t()
            o.struct_size = UInt32(MemoryLayout<bt_lender_opts_t>.size)
            o.listen_fd = fd
            withUnsafeMutableBytes(of: &o.token) { dst in token.withUnsafeBytes { dst.copyBytes(from: $0.prefix(8)) } }
            withUnsafeMutableBytes(of: &o.name) { dst in
                config.deviceName.utf8CString.withUnsafeBytes { dst.copyBytes(from: $0.prefix(dst.count - 1)) }
            }
            guard let l = bt_lender_start(&o) else { close(fd); return }
            lender = l
            lenderFD = fd
            lenderCellIndex = -2
            log.notice("[share] lending this device's cellular on port \(BT_RELAY_PORT)")
        }
        if cell != lenderCellIndex {
            lenderCellIndex = cell
            bt_lender_set_uplink(lender, Int32(BT_UPLINK_CELL), cell, nil)
        }
    }

    private func stopLending() {
        if let l = lender { bt_lender_stop(l) }
        lender = nil
        if lenderFD >= 0 { close(lenderFD) }
        lenderFD = -1
    }

    // MARK: snapshot (tick thread)

    func extras(paths: [mqvpn_path_info_t], kinds: [String: TransportKind], bluetooth: String? = nil) -> BondtunExtras {
        var x = BondtunExtras()
        let relayLabels = Set(slots.values.map(\.label))
        for p in paths where p.status != MQVPN_PATH_CLOSED {
            let raw = withUnsafeBytes(of: p.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            let kind: String
            let shown: String
            if raw == bluetooth {
                kind = "wifi"; shown = "Bluetooth"
            } else if let k = kinds[raw] {
                kind = k == .wifi ? "wifi" : "cellular"
                shown = k == .wifi ? "Wi-Fi" : "Cellular"
            } else if relayLabels.contains(raw) {
                kind = "shared"; shown = raw
            } else {
                kind = raw.hasPrefix("pdp") ? "cellular" : "wifi"; shown = raw
            }
            x.lines.append(LineSnapshot(name: shown, kind: kind, status: Int32(p.status.rawValue),
                                        srttMs: Int32(p.srtt_ms), txBytes: p.bytes_tx, rxBytes: p.bytes_rx,
                                        handle: Int64(p.handle)))
        }
        for (addr, l) in lenders.sorted(by: { $0.key < $1.key }) {
            var names: [String] = []
            if l.mask & 1 != 0 { names.append("cellular") }
            if l.mask & 2 != 0 { names.append("wi-fi") }
            let inUse = slots.keys.filter { $0.address == addr }.count
            x.lenders.append(LenderSnapshot(name: l.name, address: Self.ipString(addr), lines: names,
                                            linesInUse: inUse, refusedKey: l.refusedKey))
        }
        if config.shareCellular {
            var st = bt_lender_stats_t()
            if let l = lender { bt_lender_get_stats(l, &st) }
            x.sharing = SharingSnapshot(on: lender != nil, cellularReady: lenderCellIndex > 0,
                                        devices: st.clients,
                                        upBytes: st.up_bytes.0 &+ st.up_bytes.1,
                                        downBytes: st.down_bytes.0 &+ st.down_bytes.1,
                                        refusedKeys: st.bad_token)
        }
        lineNames.value = x.lines.map(\.name)
        x.network = networkDevices
        x.networkSelfID = networkSelfID
        return x
    }

    // MARK: helpers

    private static func pathLabel(_ name: String, _ uplink: UInt8) -> String {
        let suffix = uplink == UInt8(BT_UPLINK_CELL) ? " cell" : " wifi"
        var base = name
        while (base + suffix).utf8.count > 15 && !base.isEmpty { base.removeLast() }
        return base + suffix
    }

    static func ipString(_ a: UInt32) -> String {
        "\(a >> 24).\((a >> 16) & 255).\((a >> 8) & 255).\(a & 255)"
    }

    static func sockaddrIn(_ addr: UInt32, _ port: UInt16) -> sockaddr_in {
        var s = sockaddr_in()
        s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        s.sin_family = sa_family_t(AF_INET)
        s.sin_port = port.bigEndian
        s.sin_addr.s_addr = addr.bigEndian
        return s
    }

    /// IPv4 address, netmask (host order) and index of an interface.
    static func lanInfo(_ name: String) -> (ip: UInt32, mask: UInt32, index: UInt32)? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let ifa = cur.pointee
            if String(cString: ifa.ifa_name) == name, let a = ifa.ifa_addr, let m = ifa.ifa_netmask,
               a.pointee.sa_family == sa_family_t(AF_INET),
               (ifa.ifa_flags & UInt32(IFF_UP)) != 0 {
                let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let idx = if_nametoindex(name)
                if idx == 0 { return nil }
                return (ip: ip, mask: mask, index: idx)
            }
            p = ifa.ifa_next
        }
        return nil
    }

    /// Index of the cellular data interface that has an IPv4 address (0 = none).
    static func cellularIndex() -> Int32 {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return 0 }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("pdp_ip"), let a = ifa.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET),
               (ifa.ifa_flags & UInt32(IFF_UP)) != 0 {
                return Int32(if_nametoindex(name))
            }
            p = ifa.ifa_next
        }
        return 0
    }

    /// Non-blocking UDP socket pinned to the local-network interface.
    static func lanSocket(index: UInt32, port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        let fl = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        var buf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        var idx = index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            close(fd); return nil
        }
        if port != 0 {
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var a = sockaddrIn(0, port)
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { close(fd); return nil }
        return fd
    }
}
