// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 mp0rta and mqvpn contributors

import Foundation
import Network

/// Owns path sockets and their lifecycle. One instance per tunnel session.
/// Mobile path model: add + remove only (no drop/reactivate — those are the
/// desktop lifecycle). `slots` is confined to the tick thread: every mutation
/// AND read happens inside `engine.perform{}`. The read sources
/// (PathReadSource) never touch it — they capture their own fd/handle at
/// creation time, and every datagram is read by the engine on the tick
/// thread (the bundled bind's drain); Swift never touches one.
final class PathBinder {
    private struct PathSlot {
        var handle: mqvpn_path_handle_t
        var fd: Int32
        var source: PathReadSource
        var ifname: String
    }
    private let engine: MqvpnEngine
    private var slots: [NWInterface.InterfaceType: PathSlot] = [:]  // tick-thread confined
    private var monitors: [NWInterface.InterfaceType: NWPathMonitor] = [:]
    private var pollTimer: Timer?   // tick-thread confined
    /// A line whose sends the phone has refused this long (ms) is dropped
    /// (dropRefusedLines). RelayManager uses it for borrowed lines.
    static let refusedDropMs: Int32 = 1000
    /// Lines dropped for refused sends, by type, and when each may come back.
    private var refusedHold: [NWInterface.InterfaceType: RefusedHold] = [:]  // tick-thread confined
    private let monitorQueue = DispatchQueue(label: "org.mqvpn.app.pathmon")
    // One enter per read source (PathReadSource.init) against the leave at
    // the end of its cancel chain: stop(completion:) notifies on it once
    // every fd is closed AND its release was reported to the library.
    private let fence = DispatchGroup()

    /// Interface types this session may use; an Off type is never probed or
    /// registered. WiFi stays first (primary path ordering, see reconcile).
    private let monitoredTypes: [NWInterface.InterfaceType]
    /// Interface types that join with MQVPN_PATH_FLAG_BACKUP; empty unless
    /// the session uses backup paths (SplitSettings.usesBackupPaths).
    private let backupTypes: Set<NWInterface.InterfaceType>

    /// The Wi-Fi's router (host order), from the last Wi-Fi look; nil when
    /// there is no Wi-Fi. Tick thread. RelayManager reads it.
    private(set) var wifiGateway: UInt32?
    /// Set by the provider: true while the Wi-Fi is a lender's hotspot whose
    /// borrowed line works (LenderHotspot). Then the Wi-Fi gets no line of its
    /// own, so nothing goes out as carrier-counted hotspot data. Tick thread.
    var holdsWifi: ((UInt32) -> Bool)?
    private var wifiHeld = false
    /// Set by the provider: true while the Bluetooth internet on this interface
    /// comes from a device whose cellular is already borrowed. Tick thread.
    var holdsBluetooth: ((String) -> Bool)?
    private var bluetoothHeld = false
    /// What iOS calls Wi-Fi but isn't the phone's own (en0). Tick thread.
    private var wifiOther: [NWInterface] = []

    /// Bluetooth internet as an extra line; nil: never. Its slot is under
    /// bluetoothType, which no other line of this phone has.
    private var bluetooth: BluetoothLine?   // tick-thread confined
    private static let bluetoothType = NWInterface.InterfaceType.other

    init(engine: MqvpnEngine, policy: PathPolicy = PathPolicy(), usesBackupPaths: Bool,
         bluetooth: Bool = false) {
        self.engine = engine
        self.bluetooth = bluetooth ? BluetoothLine() : nil
        monitoredTypes = policy.enabledKinds.map(\.interfaceType)
        backupTypes = usesBackupPaths ? Set(policy.backup.map(\.interfaceType)) : []
    }
    /// True once stop() emptied the monitors (start() has run by the time
    /// any caller can observe this — reconcile/addPath are only reachable
    /// through triggers start() arms). One predicate for both guards so
    /// adding an interface type cannot desynchronize them (D8).
    var isStopped: Bool { monitors.isEmpty }

    /// Lines → Links: which of this device's own lines to fill first or last
    /// (LinkPicks.priority). Tick thread.
    func setPriorities(_ of: @escaping (TransportKind) -> Int) {
        priority = of
        for (type, slot) in slots { prioritize(type, slot.handle) }
    }
    private var priority: (TransportKind) -> Int = { _ in 0 }

    /// Bluetooth internet has none: it is an extra line of its own.
    private func prioritize(_ type: NWInterface.InterfaceType, _ handle: mqvpn_path_handle_t) {
        guard let kind = TransportKind(interfaceType: type) else { return }
        engine.setPriority(handle, priority(kind))
    }

    func start() {
        // One monitor per interface type: a single default NWPathMonitor only
        // reports the preferred path, so WiFi+cellular can never be held
        // simultaneously with it.
        //
        // The persistent monitors are TRIGGERS, not state sources. Their
        // update deliveries have been observed to stall for minutes inside
        // an NE provider (a WiFi-off unsatisfied arrived ~110 s late on
        // device), and a stalled monitor's currentPath is equally stale —
        // it only advances when a delivery lands. So every trigger funnels
        // into reconcile(), which probes FRESH state instead of trusting
        // the delivered snapshot.
        // Two passes: store every monitor in the dict BEFORE starting any.
        // A handler can fire the instant its monitor starts and hop
        // reconcile() onto the tick thread, which reads `monitors` — the
        // dict must not be concurrently mutated by this loop at that point.
        for type in monitoredTypes {
            let m = NWPathMonitor(requiredInterfaceType: type)
            m.pathUpdateHandler = { [weak self] _ in
                guard let self else { return }
                self.engine.perform { self.reconcile() }
            }
            monitors[type] = m
        }
        for (_, m) in monitors { m.start(queue: monitorQueue) }
        // Poll as the third trigger channel. Device measurement showed BOTH
        // event channels silent on a WiFi-off (monitor delivery stalled;
        // defaultPath unchanged because the tunnel stayed up via cellular),
        // leaving the dead path to server-side timeout. Probes read fresh
        // daemon state, so a 1 s cadence bounds off-detection at ~1-2 s
        // regardless of delivery stalls. Timer lives on the tick thread's
        // run loop (same pattern as the metrics collector).
        engine.perform { [weak self] in
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.renewClosedLines()
                self?.reconcile()
            }
            RunLoop.current.add(t, forMode: .default)
            self?.pollTimer = t
        }
    }

    /// Re-derive add/remove state for the monitored interface types, WiFi
    /// strictly before cellular: probes resolve asynchronously, so the
    /// cellular probe only starts after the WiFi result was applied. This
    /// keeps the first registration (and therefore the QUIC primary path)
    /// deterministically on WiFi at session start. Called on the tick
    /// thread from three trigger channels: persistent monitor deliveries,
    /// the provider's NEProvider.defaultPath KVO, and the 1 s poll timer.
    /// Overlapping triggers are safe: results funnel into
    /// addPath/removePath, whose guards make repeats no-ops.
    func reconcile() {
        guard !isStopped else { return }   // after stop(): no-op
        dropRefusedLines()
        probeChain(monitoredTypes[...])
    }

    /// While another line is up, the engine retries a send the phone refuses
    /// on the same line (its socket tied to an interface state that went
    /// away), so everything waiting for that line stays there: it never left,
    /// so no timeout marks the line dead. Only removing the line moves that
    /// data to the other lines. A line refused for refusedDropMs straight is
    /// dropped; addPath builds it again on a fresh socket once its hold is
    /// over, if iOS still shows it up.
    private func dropRefusedLines() {
        let now = Self.nowMs()
        for (type, slot) in slots where engine.sendRefusedMs(slot.handle) >= Self.refusedDropMs {
            let wait = refusedHold[type, default: RefusedHold()].dropped(at: now)
            log.notice("path dropped type=\(String(describing: type), privacy: .public): sends refused, back in \(wait) ms")
            removePath(type: type)
        }
    }

    /// Once a second, while the Bluetooth line is up: opens the lines the
    /// engine has given up on again (BluetoothLine).
    private func renewClosedLines() {
        guard !isStopped, bluetooth != nil else { return }
        // A removed line stays listed as closed for a while: only one that
        // still has its socket here was given up on.
        let closed = slots[Self.bluetoothType] == nil && !bluetoothHeld ? [] : engine.paths().filter { p in
            p.status == MQVPN_PATH_CLOSED && slots.values.contains { $0.handle == p.handle }
        }.map { Int64($0.handle) }
        for id in bluetooth?.renew(now: Self.nowMs(), closed: closed) ?? [] {
            guard let type = slots.first(where: { Int64($0.value.handle) == id })?.key else { continue }
            log.notice("path type=\(String(describing: type), privacy: .public) was given up on: opening it again")
            removePath(type: type)   // reconcile adds it on a fresh socket
        }
    }

    /// Bluetooth's turn in reconcile: a fresh look (as probe) at internet
    /// that is neither Wi-Fi nor cellular. iOS may call Bluetooth internet
    /// "other", "wired" or even "Wi-Fi", so the interface's name decides.
    private func probeBluetooth(_ wifiSeen: [NWInterface]) {
        guard bluetooth != nil else { return }
        let p = NWPathMonitor(prohibitedInterfaceTypes: [.wifi, .cellular, .loopback])
        var fired = false   // monitorQueue-confined
        p.pathUpdateHandler = { [weak self] path in
            guard !fired else { return }
            fired = true
            p.cancel()
            p.pathUpdateHandler = nil
            let seen = path.status == .satisfied ? path.availableInterfaces : []
            self?.engine.perform { self?.applyBluetooth(seen + wifiSeen) }
        }
        p.start(queue: monitorQueue)
        monitorQueue.asyncAfter(deadline: .now() + 3.0) {
            guard !fired else { return }
            fired = true
            p.cancel()
            p.pathUpdateHandler = nil
        }
    }

    private func applyBluetooth(_ seen: [NWInterface]) {
        guard !isStopped else { return }
        let type = Self.bluetoothType
        let there = seen.filter { BluetoothLine.usable($0.name) }
        let up = there.filter { !(holdsBluetooth?($0.name) ?? false) }
        let held = up.count < there.count
        if held != bluetoothHeld {
            bluetoothHeld = held
            log.notice("bluetooth: \(held ? "that device's cellular is already borrowed: no second line on it" : "its line allowed", privacy: .public)")
        }
        switch LineBinding.step(bound: slots[type]?.ifname, available: up.map(\.name)) {
        case .keep:
            break
        case .add:
            log.notice("bluetooth: using \(up[0].name, privacy: .public), which iOS calls \(String(describing: up[0].type), privacy: .public)")
            addPath(type: type, iface: up[0])
        case .remove:
            removePath(type: type)
        case .move:
            removePath(type: type)
            refusedHold[type] = nil
            addPath(type: type, iface: up[0])
        }
    }

    private static func nowMs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }

    private func probeChain(_ types: ArraySlice<NWInterface.InterfaceType>) {
        guard let first = types.first else { probeBluetooth(wifiOther); return }
        probe(first) { [weak self] in self?.probeChain(types.dropFirst()) }
    }

    /// One-shot fresh path lookup. A NEW NWPathMonitor registration always
    /// receives an initial update reflecting current daemon state on start,
    /// independent of any stalled long-lived monitor — that first delivery
    /// is taken as the truth, then the probe is cancelled. The probe object
    /// is kept alive by its own handler's capture until it fires.
    /// `then` runs on the tick thread after the result (or timeout) was
    /// applied.
    private func probe(_ type: NWInterface.InterfaceType,
                       then: (() -> Void)?) {
        let p = NWPathMonitor(requiredInterfaceType: type)
        var fired = false   // monitorQueue-confined (handler queue)
        p.pathUpdateHandler = { [weak self] path in
            guard !fired else { return }
            fired = true
            p.cancel()
            // Break the wrapper<->handler retain cycle: cancel() alone does
            // not release the stored Swift closure that keeps `p` alive.
            p.pathUpdateHandler = nil
            guard let self else { return }
            let all = path.status == .satisfied ? path.availableInterfaces.filter { $0.type == type } : []
            let gateway: UInt32? = type == .wifi ? path.gateways.lazy.compactMap { g -> UInt32? in
                guard case let .hostPort(host, _) = g, case let .ipv4(a) = host, a.rawValue.count == 4 else { return nil }
                return a.rawValue.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            }.first : nil
            self.engine.perform {   // hop to tick thread
                var held = false
                // The iPhone's Wi-Fi is always en0: any other interface iOS
                // calls Wi-Fi is left to the Bluetooth line.
                let seen = type == .wifi && self.bluetooth != nil ? all.filter { $0.name == "en0" } : all
                if type == .wifi {
                    self.wifiOther = all.filter { $0.name != "en0" }
                    self.wifiGateway = seen.isEmpty ? nil : gateway
                    held = self.wifiGateway.map { self.holdsWifi?($0) ?? false } ?? false
                    if held != self.wifiHeld {
                        self.wifiHeld = held
                        log.notice("wifi: \(held ? "a lender's hotspot, its borrowed line works: no Wi-Fi line (no hotspot data)" : "Wi-Fi line allowed", privacy: .public)")
                    }
                }
                let up = held ? [] : seen
                switch LineBinding.step(bound: self.slots[type]?.ifname, available: up.map(\.name)) {
                case .keep:
                    break
                case .add:
                    self.addPath(type: type, iface: up[0])
                case .remove:
                    self.removePath(type: type)
                case .move:
                    // Data moved to the other eSIM: follow it now. A hold from
                    // refused sends was about the old interface, not this one.
                    let from = self.slots[type]?.ifname ?? "-"
                    let to = up[0].name
                    log.notice("path moved type=\(String(describing: type), privacy: .public): \(from, privacy: .public) -> \(to, privacy: .public)")
                    self.removePath(type: type)
                    self.refusedHold[type] = nil
                    self.addPath(type: type, iface: up[0])
                }
                then?()
            }
        }
        p.start(queue: monitorQueue)
        // The initial delivery is documented behavior but this file exists
        // because path-daemon deliveries can stall inside an NE provider —
        // bound the probe's lifetime; the next trigger simply re-probes.
        monitorQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard !fired else { return }
            fired = true
            p.cancel()
            p.pathUpdateHandler = nil
            if let self, let then { self.engine.perform { then() } }
        }
    }

    /// Socket preparation + registration. Runs on the tick thread.
    private func addPath(type: NWInterface.InterfaceType, iface: NWInterface) {
        // isStopped: an in-flight probe chain can reach here after stop()
        // (its hop was queued before); without this guard the new source
        // would enter the fence after the notify was registered and the
        // fence would never close.
        guard !isStopped, slots[type] == nil else { return }   // stopped / already bound
        if let h = refusedHold[type], !h.allows(Self.nowMs()) { return }   // dropped for refused sends: not yet
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { log.error("socket() errno=\(errno)"); return }
        // 1. non-blocking (Darwin Swift imports fcntl with 3 args)
        let fl = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        // 2. Pre-set socket buffers. Darwin REJECTS oversize SO_SNDBUF/RCVBUF
        //    with ENOBUFS and keeps the previous value (no clamping like
        //    Linux); the bind later requests 7 MiB (socket_buf_bytes = 0) and
        //    only logs a WARN on refusal, so this pre-set is what actually
        //    survives if that request fails.
        var buf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        // 3. MANDATORY interface bind. Once the tunnel installs the default
        //    route, an unbound provider socket would route into the tunnel
        //    itself (self-capture) — binding is an invariant, not an option.
        var idx = UInt32(iface.index)
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx,
                         socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            log.error("IP_BOUND_IF(\(iface.name, privacy: .public)) errno=\(errno)")
            close(fd); return
        }
        // 4. bind(port 0) → 5. getsockname() → local addr into the descriptor
        var any = sockaddr_in()
        any.sin_family = sa_family_t(AF_INET)
        let rc = withUnsafePointer(to: &any) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { log.error("bind errno=\(errno)"); close(fd); return }
        var desc = mqvpn_path_desc_t()
        desc.struct_size = UInt32(MemoryLayout<mqvpn_path_desc_t>.size)
        withUnsafeMutableBytes(of: &desc.iface) { dst in
            iface.name.utf8CString.withUnsafeBytes { src in
                dst.copyBytes(from: src.prefix(dst.count - 1))
            }
        }
        var lalen = socklen_t(128)
        withUnsafeMutableBytes(of: &desc.local_addr) { la in
            _ = getsockname(fd, la.baseAddress!.assumingMemoryBound(to: sockaddr.self), &lalen)
        }
        desc.local_addr_len = UInt32(lalen)
        // Failover: a backup carries traffic only while no other path does.
        // Under wlb the flag makes it an extra line for uploads: Bluetooth
        // (tools/engine-patches.sh 15).
        if backupTypes.contains(type) || type == Self.bluetoothType {
            desc.flags |= 1   // MQVPN_PATH_FLAG_BACKUP
        }
        // 6. register with the engine (we are on the tick thread already):
        //    the fd is wrapped in the bundled bind and handed to the library
        let (handle, outcome) = engine.addPath(fd, desc: &desc)
        guard handle >= 0 else {
            // Registration refused (bind construction failed or no handle
            // slot; outcome is NOT written). Surface it — this is exactly
            // what the failover-flap gate measures — and release the fd,
            // which is still ours (no ctx holds it any more).
            log.error("add_path failed iface=\(iface.name, privacy: .public) handle=\(handle)")
            close(fd)
            return
        }
        log.notice("add_path outcome=\(outcome.rawValue) iface=\(iface.name, privacy: .public)")
        // First successful path unlocks the connection (server addr + connect).
        engine.connectIfNeeded()
        // A line that came back while the engine waits to reconnect: now.
        engine.retryNowIfWaiting()
        // 7. Read source AFTER successful registration; it captures fd/handle
        //    (immutable). Readable → one hop → the engine drains the socket on
        //    the tick thread; cancel → the cancel handler hops close(fd) and
        //    the release report to the tick thread (never on monitorQueue,
        //    never before the cancel handler ran) → the fence is left.
        //    Datagrams arriving between add and resume just wait in the
        //    socket buffer.
        let source = PathReadSource(
            fd: fd, queue: monitorQueue, fence: fence,
            hop: { [engine] in engine.perform($0) },
            drain: { [engine] in engine.drain(handle) },
            released: { [engine] in engine.pathReleased(handle) })
        source.resume()
        slots[type] = PathSlot(handle: handle, fd: fd, source: source, ifname: iface.name)
        prioritize(type, handle)
        log.notice("path added type=\(String(describing: type), privacy: .public) fd=\(fd) handle=\(handle)")
    }

    /// Failover teardown. Runs on the tick thread.
    /// Order: orderly engine removal first, then cancel (whose chain closes
    /// the fd and reports the release back on the tick thread).
    private func removePath(type: NWInterface.InterfaceType) {
        guard let slot = slots.removeValue(forKey: type) else { return }
        engine.removePath(slot.handle)
        slot.source.cancel()
        log.notice("path removed type=\(String(describing: type), privacy: .public) handle=\(slot.handle)")
    }

    /// Full teardown for stopTunnel (tick thread). Mirrors removePath(type:)
    /// for every live slot, cancels the monitors, then registers the
    /// completion to run (hopped back to the tick thread) once every path's
    /// release hop has closed its fd and reported the release. Returns
    /// without waiting: blocking the tick thread here would deadlock the
    /// very hops the fence waits on.
    func stop(completion: @escaping () -> Void) {
        pollTimer?.invalidate()
        pollTimer = nil
        for type in Array(slots.keys) {
            removePath(type: type)
        }
        for (_, m) in monitors { m.cancel() }
        monitors.removeAll()
        fence.notify(queue: monitorQueue) { [engine] in
            engine.perform(completion)
        }
    }

    /// The interface the Bluetooth line is on now (tick thread).
    var bluetoothInterface: String? { slots[Self.bluetoothType]?.ifname }

    /// ifname -> transport of every bound path, for the app snapshot (tick thread).
    func pathKinds() -> [String: TransportKind] {
        var out: [String: TransportKind] = [:]
        for (type, slot) in slots { out[slot.ifname] = TransportKind(interfaceType: type) }
        return out
    }

    /// Current (ifname, fd) per live slot, for GateMetrics' getsockopt
    /// snapshot. Tick-thread only, like all other `slots` access.
    func currentFds() -> [(String, Int32)] {
        slots.values.map { ($0.ifname, $0.fd) }
    }
}
