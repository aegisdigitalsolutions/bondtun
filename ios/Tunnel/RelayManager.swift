// Bondtun line sharing inside the tunnel extension (relay/bt_relay.h):
//
//  * Borrow: finds devices that share their lines (the S26 running Bondtun
//    Share, another iPhone running Bondtun) by probing the subnet of every
//    local link (LocalLinks: joined Wi-Fi, own hotspot, Bluetooth, cable),
//    and adds one engine path per shared line. Those paths send to the
//    sharing device, which forwards to the exit server out of its own line.
//    A line reachable over two links is bonded once and moves between them
//    (LinkChoice).
//  * Share: when turned on, this device lends its cellular line to the
//    others the same way, on every link.
//
// Each link has its own sockets, so one that comes or goes leaves the others
// alone. A link iOS won't let the extension use just stays empty.
//
// THREADING: everything except the socket read handlers runs on the engine's
// tick thread (engine.perform), like PathBinder.
import Foundation
import Network

final class RelayManager {
    private struct Link {
        let info: LocalLink
        var probeFD: Int32 = -1
        var probeSource: DispatchSourceRead?
        // sharing: this device lends its cellular on this link
        var lender: OpaquePointer?
        var lenderFD: Int32 = -1
        var lenderCellIndex: Int32 = -2
    }
    private struct Lender {
        var name: String
        var mask: UInt8              // the lines worth borrowing
        var firstSeen: UInt64
        var lastSeen: UInt64
        var refusedKey: Bool
        var refusesUs = false        // told not to lend to this device
    }
    private struct Slot {
        var handle: mqvpn_path_handle_t
        var fd: Int32
        var source: PathReadSource
        var created: UInt64
        var lastHello: UInt64
        var label: String
    }
    /// A device on one link. The address alone won't do: every iPhone's
    /// hotspot is 172.20.10.1.
    private struct Place: Hashable { let link: String; let address: UInt32 }   // host order
    private struct Key: Hashable { let place: Place; let uplink: UInt8 }

    private let engine: MqvpnEngine
    private let config: BondtunTunnelConfig
    private let token: [UInt8]?
    private let backup: Bool
    private let queue = DispatchQueue(label: "bondtun.relay")
    private let fence = DispatchGroup()

    private var links: [String: Link] = [:]   // by interface name
    /// Links over Wi-Fi Aware that are up, by name, and what makes them (AwareLines; nil: off).
    private var bridges: [String: AwareBridge] = [:]
    private var stopAware: (() -> Void)?
    private var awareReport: (() -> AwareReport)?
    private var lenders: [Place: Lender] = [:]
    /// The super network: local addresses of your devices that share lines,
    /// worked out from the device list the hello loop fetches. Asked directly,
    /// besides the search of each link's own subnet.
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
    private var resting = LinkRest<Key>()
    /// Borrowed lines benched for lag (LagBench), by label: a laggy line is
    /// laggy over every link. Kept across drops so a line that keeps going bad
    /// stays out longer each time.
    private var lagBench: [String: LagBench] = [:]
    private var benchedUntil: [String: UInt64] = [:]
    /// The links chosen by hand (Lines → Links).
    private var picks: LinkPicks
    private var timer: Timer?
    private var started: UInt64 = 0
    private var lastProbe: UInt64 = 0
    private var lastLinkCheck: UInt64 = 0
    private var stopped = false

    /// The Wi-Fi's router (PathBinder.wifiGateway), set by the provider. Tick thread.
    var wifiGateway: (() -> UInt32?)?

    init(engine: MqvpnEngine, config: BondtunTunnelConfig, picks: LinkPicks, borrowedAsBackup: Bool) {
        self.engine = engine
        self.config = config
        self.picks = picks
        self.token = config.relayToken
        self.backup = borrowedAsBackup || config.borrowedAsBackup
    }

    private static func nowMs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }

    /// Starts discovery / sharing. Call once, any thread.
    func start() {
        guard token != nil else { return }   // no team key: nothing to share or borrow
        bt_relay_set_name(LinkPicks.wireName(config.deviceName))
        engine.perform { [weak self] in
            guard let self, !self.stopped else { return }
            self.started = Self.nowMs()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.current.add(t, forMode: .default)
            self.timer = t
            self.startAware()
            self.tick()
        }
    }

    /// Removes every borrowed line, stops sharing, then calls completion on the
    /// tick thread once every relay socket is closed and released. Tick thread.
    func stop(completion: @escaping () -> Void) {
        stopped = true
        timer?.invalidate()
        timer = nil
        stopAware?()
        bridges.removeAll()
        for name in Array(links.keys) { closeLink(name) }
        fence.notify(queue: queue) { [engine] in engine.perform(completion) }
    }

    /// Each link over Wi-Fi Aware joins the others when it comes up. Tick thread.
    private func startAware() {
        guard #available(iOS 26.0, *), let role = config.awareLines else { return }
        let lines = AwareLines(role: role, up: { [weak self, engine] name, bridge in
            _ = engine.perform {
                guard let self, !self.stopped else { return }
                self.bridges[name] = bridge
                self.lastLinkCheck = 0
            }
        }, down: { [weak self, engine] name in
            _ = engine.perform {
                guard let self, !self.stopped else { return }
                self.bridges[name] = nil
                self.lastLinkCheck = 0
            }
        })
        stopAware = { lines.stop() }
        awareReport = { lines.report }
    }

    // MARK: periodic work (tick thread)

    private func tick() {
        guard !stopped, let token else { return }
        let now = Self.nowMs()
        if now - lastLinkCheck >= 3000 || links.isEmpty {
            lastLinkCheck = now
            refreshLinks()
            if config.shareCellular { refreshLending() }
        }
        guard config.borrowLines, engine.canAddPaths else { return }
        moveLines(now)
        // probe: every 2 s for the first 20 s and while a line is silent
        // (is its device still there on another link?), then every 10 s
        let silent = slots.values.contains { now > answered($0) + 3000 }
        let every: UInt64 = (now - started < 20_000 || silent) ? 2000 : 10_000
        if now - lastProbe >= every {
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
                lenders[key.place]?.refusedKey = true
                dropSlot(key, why: "wrong team key")
            } else if st.last_status == Int32(BT_ACK_DOWN) {
                dropSlot(key, why: "line not connected on the sharing device")
            } else if age > 15_000 && (st.acked_ms == 0 || now > st.acked_ms + 15_000) {
                dropSlot(key, why: "no answer from the sharing device")
            } else if engine.sendRefusedMs(slot.handle) >= PathBinder.refusedDropMs {
                // The phone refuses every send to the sharing device: the
                // engine keeps this line's waiting data on it until it's gone.
                dropSlot(key, why: "sends refused")
            } else if key.place.link == Self.wifiName, key.place.address == wifiGateway?() {
                // On this lender's own hotspot the Wi-Fi rides the very same
                // cellular: no other line to move to without hotspot data.
                lagBench[slot.label] = nil
            } else if let d = Self.delays(of: slot.handle, in: infos) {
                let (srtt, best) = d
                var bench = lagBench[slot.label] ?? LagBench(limitMs: config.borrowedLagLimitMs)
                if bench.check(now: now, age: age, srttMs: srtt, bestOtherMs: best, wifiMs: Self.wifiDelay(in: infos)) {
                    let wait = bench.benched(at: now)
                    lagBench[slot.label] = bench
                    log.notice("[relay] removing \(slot.label, privacy: .public): laggy, \(srtt) ms against \(best ?? 0) ms on the best other line; back in \(wait / 1000) s")
                    removeSlot(key)
                    benchedUntil[slot.label] = now + wait
                } else {
                    lagBench[slot.label] = bench
                }
            }
        }
        // forget devices that stopped answering probes
        for (place, l) in lenders where now > l.lastSeen + 35_000 {
            for key in slots.keys where key.place == place { dropSlot(key, why: "device gone") }
            lenders.removeValue(forKey: place)
        }
    }

    /// When a borrowed line's device last said its line is up, or when the line was added.
    private func answered(_ slot: Slot) -> UInt64 {
        max(slot.created, engine.relayStatus(slot.handle)?.acked_ms ?? 0)
    }

    /// Moves each line to another link to the same device when that is better
    /// (LinkChoice). The engine moves what was waiting on the old path.
    private func moveLines(_ now: UInt64) {
        for (key, slot) in slots {
            guard let link = links[key.place.link] else { continue }
            let inUse = LinkChoice.InUse(rank: link.info.kind.rank, answeredMs: answered(slot))
            for (place, l) in lenders where place != key.place && l.mask & (1 << key.uplink) != 0
                && Self.pathLabel(l.name, key.uplink) == slot.label {
                let to = Key(place: place, uplink: key.uplink)
                guard let other = links[place.link], picks.uses(l.name, other.info.kind), resting.allows(to, now: now),
                      LinkChoice.moves(from: inUse, to: .init(rank: other.info.kind.rank, firstMs: l.firstSeen,
                                                              heardMs: l.lastSeen), now: now) else { continue }
                log.notice("[relay] moving \(slot.label, privacy: .public): \(key.place.link, privacy: .public) -> \(place.link, privacy: .public)")
                removeSlot(key)
                if LinkChoice.silent(inUse, now: now) { resting.rest(key, now: now) }
                ensureSlot(place, uplink: key.uplink, name: l.name)
                break
            }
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
        if picks.role(TransportKind.wifi.rawValue) == .main { return false }
        let now = Self.nowMs()
        let borrowed: [LenderHotspot.Borrowed] = slots.compactMap { key, slot in
            guard key.place.link == Self.wifiName, let st = engine.relayStatus(slot.handle) else { return nil }
            return LenderHotspot.Borrowed(address: key.place.address, cellular: key.uplink == UInt8(BT_UPLINK_CELL),
                                          ackedMs: st.acked_ms)
        }
        return LenderHotspot.holdsWifi(gateway: gateway, borrowed: borrowed, now: now)
    }

    /// PathBinder asks (tick thread): does the Bluetooth internet on `interface`
    /// come from a device whose cellular is already borrowed and answering?
    func holdsBluetooth(interface: String) -> Bool {
        let cell = UInt8(BT_UPLINK_CELL)
        let there = Set(lenders.filter { $0.key.link == interface }.map { Self.pathLabel($0.value.name, cell) })
        guard !there.isEmpty else { return false }
        let borrowed = slots.compactMap { key, slot -> (label: String, ackedMs: UInt64)? in
            guard key.uplink == cell, let st = engine.relayStatus(slot.handle) else { return nil }
            return (slot.label, st.acked_ms)
        }
        return LenderHotspot.holdsBluetooth(there: there, borrowed: borrowed, now: Self.nowMs())
    }

    /// A switch in Lines → Links: applied at once, without reconnecting. Tick thread.
    func setPicks(_ new: LinkPicks) {
        guard !stopped, new != picks else { return }
        picks = new
        for link in links.values { bt_lender_set_blocked(link.lender, picks.notLentTo) }
        for (key, slot) in slots {
            guard let l = lenders[key.place] else { continue }
            engine.setPriority(slot.handle, picks.priority(LinkPicks.device(l.name)))
        }
        for (place, l) in lenders {
            guard let kind = links[place.link]?.info.kind, !picks.uses(l.name, kind) else { continue }
            for key in slots.keys where key.place == place {
                log.notice("[relay] removing \(self.slots[key]?.label ?? "?", privacy: .public): its link was switched off")
                removeSlot(key)
            }
        }
        // the ones switched on: those that answered lately now, the rest once they answer
        resting.clear()
        let now = Self.nowMs()
        for (place, l) in lenders where !l.refusedKey && now < l.lastSeen + 12_000 {
            for u in 0..<UInt8(BT_UPLINKS) where l.mask & (1 << u) != 0 { ensureSlot(place, uplink: u, name: l.name) }
        }
        lastProbe = 0
    }

    private func dropSlot(_ key: Key, why: String) {
        log.notice("[relay] removing \(self.slots[key]?.label ?? "?", privacy: .public): \(why, privacy: .public)")
        removeSlot(key)
        resting.rest(key, now: Self.nowMs())
    }

    private func removeSlot(_ key: Key) {
        guard let slot = slots.removeValue(forKey: key) else { return }
        engine.removePath(slot.handle)
        slot.source.cancel()   // closes the fd, then reports the release on the tick thread
    }

    // MARK: local links

    private static let wifiName = "en0"

    /// Opens links that came up and closes those that went away or got another address.
    private func refreshLinks() {
        let now = LocalLinks.current() + bridges.map { LocalLink.aware($0.key, port: $0.value.borrowPort) }
        for (name, link) in links where !now.contains(link.info) { closeLink(name) }
        for info in now where links[info.name] == nil {
            links[info.name] = openLink(info)
            lastProbe = 0   // ask on it now
        }
    }

    private func openLink(_ info: LocalLink) -> Link {
        var link = Link(info: info)
        log.notice("[relay] link up: \(info.name, privacy: .public) (\(info.kind.shown, privacy: .public)) \(Self.ipString(info.ip), privacy: .public)")
        guard config.borrowLines else { return link }
        guard let fd = Self.lanSocket(index: info.index) else {
            log.error("[relay] no socket on \(info.name, privacy: .public) errno=\(errno)")
            return link
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            src.suspend()
            guard let self else { return }
            let ok = self.engine.perform {
                defer { src.resume() }
                self.readOffers(fd, on: info.name)
            }
            if !ok { src.resume() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        link.probeFD = fd
        link.probeSource = src
        return link
    }

    private func closeLink(_ name: String) {
        for key in slots.keys where key.place.link == name { removeSlot(key) }
        for place in lenders.keys where place.link == name { lenders.removeValue(forKey: place) }
        stopLending(name)
        links[name]?.probeSource?.cancel()   // closes the fd
        if links.removeValue(forKey: name) != nil {
            log.notice("[relay] link down: \(name, privacy: .public)")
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
        var peers: [UInt32] = networkPeers
        for p in config.peers {
            var a = in_addr()
            if inet_pton(AF_INET, p.trimmingCharacters(in: .whitespaces), &a) == 1 {
                peers.append(UInt32(bigEndian: a.s_addr))
            }
        }
        let own = links.values.map(\.info.ip)
        for (name, link) in links where link.probeFD >= 0 {
            var refused: Int32 = 0
            var sent = 0
            token.withUnsafeBufferPointer { tok in
                for t in LocalLinks.targets(on: link.info, peers: peers, own: own) {
                    var sa = Self.sockaddrIn(t, link.info.port)
                    let rc = withUnsafePointer(to: &sa) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            bt_relay_probe_send(link.probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size), tok.baseAddress)
                        }
                    }
                    if rc < 0 { refused = errno } else { sent += 1 }
                }
            }
            if sent == 0, refused != 0 {
                log.notice("[relay] can't ask on \(name, privacy: .public): errno=\(refused)")
            }
        }
    }

    private func readOffers(_ fd: Int32, on name: String) {
        guard !stopped, let link = links[name], link.probeFD == fd else { return }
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
            var said = [CChar](repeating: 0, count: nameCap)
            guard bt_relay_parse_offer(buf, n, &mask, &said, nameCap) == 1 else { continue }
            let addr = UInt32(bigEndian: from.sin_addr.s_addr)
            let shown = String(cString: said)
            // this device's own lender, reached around some corner
            if link.info.kind != .aware, shown == LinkPicks.wireName(config.deviceName), links.values.contains(where: { $0.info.ip == addr && $0.info.name != name }) { continue }
            let place = Place(link: name, address: addr)
            let now = Self.nowMs()
            if lenders[place] == nil {
                log.notice("[relay] found \(shown, privacy: .public) on \(name, privacy: .public)")
            }
            var l = lenders[place] ?? Lender(name: shown, mask: 0, firstSeen: now, lastSeen: 0, refusedKey: false)
            l.name = shown.isEmpty ? Self.ipString(addr) : shown
            l.refusesUs = mask & UInt8(BT_OFFER_NOT_YOU) != 0
            l.mask = LocalLinks.borrowable(mask & 3, on: link.info.kind)
            l.lastSeen = now
            lenders[place] = l
            for u in 0..<UInt8(BT_UPLINKS) where l.mask & (1 << u) != 0 { ensureSlot(place, uplink: u, name: l.name) }
        }
    }

    private func ensureSlot(_ place: Place, uplink: UInt8, name: String) {
        let key = Key(place: place, uplink: uplink)
        let role = picks.role(LinkPicks.device(name))
        guard slots[key] == nil, role != .off, let link = links[place.link], picks.uses(name, link.info.kind), let token, engine.canAddPaths else { return }
        guard resting.allows(key, now: Self.nowMs()) else { return }
        let label = Self.pathLabel(name, uplink)
        if let until = benchedUntil[label], Self.nowMs() < until { return }
        // the same lender answering at a second address, or over a second link, is the same line: one path, not two
        if slots.values.contains(where: { $0.label == label }) { return }
        guard let fd = Self.lanSocket(index: link.info.index) else { return }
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
        // MQVPN_PATH_FLAG_BACKUP. Bluetooth is too slow to bond like the rest, so
        // under wlb it is an extra line for uploads (engine-patches.sh 15); iOS
        // doesn't tell it from a cable. Moved to Wi-Fi it is a new path, without it.
        switch role {
        case .main, .off: break
        case .backup: desc.flags |= 1
        case .together: if backup || link.info.kind == .other { desc.flags |= 1 }
        }
        var relay = sockaddr_storage()
        var sin = Self.sockaddrIn(place.address, link.info.port)
        withUnsafeMutableBytes(of: &relay) { dst in
            withUnsafeBytes(of: &sin) { src in dst.copyBytes(from: src) }
        }
        let (handle, outcome) = engine.addRelayPath(fd, relay: relay,
                                                    relayLen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                                    uplink: uplink, token: token, desc: &desc)
        guard handle >= 0 else {
            log.error("[relay] add_path failed for \(label, privacy: .public)")
            close(fd)
            resting.rest(key, now: Self.nowMs())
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
        engine.setPriority(handle, picks.priority(LinkPicks.device(name)))
        log.notice("[relay] added \(label, privacy: .public) over \(place.link, privacy: .public) handle=\(handle) outcome=\(outcome.rawValue)")
    }

    // MARK: sharing this device's cellular

    private func refreshLending() {
        guard let token else { return }
        let cell = Self.cellularIndex()
        for (name, link) in links {
            var link = link
            if link.lender == nil {
                // bound to the link's own address, so every link can have the port;
                // the Wi-Fi Aware ones are all on 127.0.0.1, so each gets its own
                let aware = link.info.kind == .aware
                guard let fd = Self.lanSocket(index: link.info.index, address: link.info.ip,
                                              port: aware ? 0 : UInt16(BT_RELAY_PORT)) else {
                    log.error("[share] can't listen on \(name, privacy: .public) errno=\(errno)")
                    continue
                }
                var o = bt_lender_opts_t()
                o.struct_size = UInt32(MemoryLayout<bt_lender_opts_t>.size)
                o.listen_fd = fd
                withUnsafeMutableBytes(of: &o.token) { dst in token.withUnsafeBytes { dst.copyBytes(from: $0.prefix(8)) } }
                withUnsafeMutableBytes(of: &o.name) { dst in
                    LinkPicks.wireName(config.deviceName).utf8CString.withUnsafeBytes { dst.copyBytes(from: $0.prefix(dst.count - 1)) }
                }
                guard let l = bt_lender_start(&o) else { close(fd); continue }
                bt_lender_set_blocked(l, picks.notLentTo)
                link.lender = l
                link.lenderFD = fd
                if aware { bridges[name]?.setLender(port: AwareBridge.port(of: fd)) }
                log.notice("[share] lending this device's cellular on \(name, privacy: .public) port \(BT_RELAY_PORT)")
            }
            if cell != link.lenderCellIndex {
                link.lenderCellIndex = cell
                bt_lender_set_uplink(link.lender, Int32(BT_UPLINK_CELL), cell, nil)
            }
            links[name] = link
        }
    }

    private func stopLending(_ name: String) {
        guard let link = links[name] else { return }
        if let l = link.lender { bt_lender_stop(l) }
        if link.lenderFD >= 0 { close(link.lenderFD) }
        links[name]?.lender = nil
        links[name]?.lenderFD = -1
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
        let labels = Set(slots.values.map(\.label))
        for (place, l) in lenders.sorted(by: { ($0.value.name, $0.key.link, $0.key.address) < ($1.value.name, $1.key.link, $1.key.address) }) {
            var names: [String] = []
            if l.mask & 1 != 0 { names.append("cellular") }
            if l.mask & 2 != 0 { names.append("wi-fi") }
            let inUse = slots.keys.filter { $0.place == place }.count
            let elsewhere = (0..<UInt8(BT_UPLINKS)).contains { l.mask & (1 << $0) != 0 && labels.contains(Self.pathLabel(l.name, $0)) }
            x.lenders.append(LenderSnapshot(name: l.name, address: Self.ipString(place.address), lines: names,
                                            linesInUse: inUse, refusedKey: l.refusedKey,
                                            link: links[place.link]?.info.kind.rawValue,
                                            backup: inUse == 0 && elsewhere, refusesUs: l.refusesUs))
        }
        if config.shareCellular {
            var clients: UInt64 = 0, up: UInt64 = 0, down: UInt64 = 0, refused: UInt64 = 0
            var using: [String: (up: UInt64, down: UInt64)] = [:]
            for link in links.values {
                guard let l = link.lender else { continue }
                var st = bt_lender_stats_t()
                bt_lender_get_stats(l, &st)
                clients += st.clients
                up += st.up_bytes.0 &+ st.up_bytes.1
                down += st.down_bytes.0 &+ st.down_bytes.1
                refused += st.bad_token
                var who = [bt_borrower_t](repeating: bt_borrower_t(), count: 32)
                let n = Int(bt_lender_borrowers(l, &who, Int32(who.count)))
                for b in who.prefix(n) {
                    let name = withUnsafeBytes(of: b.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
                    let had = using[name] ?? (0, 0)
                    using[name] = (had.up &+ b.up_bytes, had.down &+ b.down_bytes)
                }
            }
            let lending = links.values.filter { $0.lender != nil }
            x.sharing = SharingSnapshot(on: !lending.isEmpty, cellularReady: lending.contains { $0.lenderCellIndex > 0 },
                                        devices: clients, upBytes: up, downBytes: down, refusedKeys: refused,
                                        borrowers: using.keys.sorted().map {
                                            BorrowerSnapshot(name: $0, upBytes: using[$0]!.up, downBytes: using[$0]!.down)
                                        })
        }
        lineNames.value = x.lines.map(\.name)
        x.aware = awareReport?()
        x.network = networkDevices
        x.networkSelfID = networkSelfID
        return x
    }

    // MARK: helpers

    private static func pathLabel(_ name: String, _ uplink: UInt8) -> String {
        LinkPicks.pathLabel(name, cellular: uplink == UInt8(BT_UPLINK_CELL))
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

    /// Non-blocking UDP socket pinned to one local link (errno is kept on failure).
    static func lanSocket(index: UInt32, address: UInt32 = 0, port: UInt16 = 0) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        let fl = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        var buf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        var idx = index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            let e = errno
            close(fd)
            errno = e
            return nil
        }
        if port != 0 {
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var a = sockaddrIn(address, port)
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(fd)
            errno = e
            return nil
        }
        return fd
    }
}
