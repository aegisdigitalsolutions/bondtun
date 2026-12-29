// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 mp0rta and mqvpn contributors
// Modified for Bondtun: rules (direct routes, blocked ranges, DNS), borrowed
// and shared lines (RelayManager), path MTU / kill-switch settings.

import NetworkExtension

class PacketTunnelProvider: NEPacketTunnelProvider {
    private typealias Coordinator = TunnelSessionCoordinator<mqvpn_tunnel_info_t>

    // Lifecycle state machine + its lock (spec D6/D8). Inputs enter the
    // coordinator under `lock`; returned actions run outside it. The same
    // lock covers `published` and the continuation so the terminal check
    // and the registration are one critical section.
    private let lock = NSLock()
    // Rebuilt in startTunnel once ProtectionSettings are parsed (before the
    // continuation is registered, so nothing can have used the default).
    private var coordinator = Coordinator()
    private var published = false
    private var startContinuation: CheckedContinuation<Void, Error>?

    // Session objects. Created as locals in startTunnel (D6 rule 4) and
    // published under `lock` only after engine.start()/binder.start()
    // returned with the coordinator still non-terminal. Published once and
    // never nil-ed again: handleAppMessage reads `snapshot` from an
    // arbitrary NE thread without the lock, so a nil-out on stop would be
    // a use-after-free race, and a reader overlapping the publish just
    // sees nil ("no data").
    private var engine: MqvpnEngine?
    private var binder: PathBinder?
    private var metrics: GateMetrics?
    private var snapshot: SnapshotCache?
    private var relays: RelayManager?
    private var defaultPathObservation: NSKeyValueObservation?

    // Bondtun rules, fixed for the session (read by every applySettings).
    private var directV4: [NEIPv4Route] = []
    private var directV6: [NEIPv6Route] = []
    private var dnsServers: [String] = ["1.1.1.1", "1.0.0.1"]
    /// Profile ipv6: use the server's IPv6 address (off: IPv6 stays blocked inside the tunnel).
    private var allowIPv6 = false
    private var blockFilter = BlockFilter([])
    /// Addresses of names under "Go direct" rules, noted from DNS answers.
    private var directNames: DirectNames?
    /// Profile memory-guard; tick-thread-confined after start.
    private var memoryBrake = MemoryBrake(guardMB: 0)

    // Written once before the continuation closure runs; read by every
    // applySettings (reconnects included). Independent of the publish gate.
    private var resolvedIP = ""

    // Server down (profile go-direct-after; 0: off, always 0 with the kill
    // switch): seconds reasserting before traffic goes direct. lastInfo is
    // the last connection's settings, which the direct settings keep the
    // address of. fallbackTask waits out the outage.
    private var goDirectAfterSec = 0
    private var lastInfo: mqvpn_tunnel_info_t?

    // The backup server (profile auto-switch): the server in the profile and
    // the backup, both looked up at start; empty while the switch is off.
    // Tick thread once the engine runs.
    private struct Server {
        let name: String
        let settings: ServerSettings
        let addr: ResolvedServerAddress
        let ip: String
    }
    private var servers: [Server] = []
    private var serverSwitch = ServerSwitch()
    private var switchTimer: Timer?
    /// What the log said last: on the backup or not.
    private var loggedBackup = false
    private var fallbackTask: Task<Void, Never>?
    /// A start iOS made that failed for good (holdDirect): ends the tunnel
    /// after a while, so iOS tries again.
    private var retryTask: Task<Void, Never>?
    /// That failure, for the app (there is no engine to report). Any thread.
    private let startProblem = LockedValue<String?>(nil)

    /// Why and when the tunnel went down (More → Drops and reconnects).
    private let tunnelLog = TunnelLogStore()
    private var aliveTask: Task<Void, Never>?

    // Super network: the hello loop runs here (not in the app) so it keeps
    // going while the app is backgrounded. Set at publish / first settings.
    var networkTask: Task<Void, Never>?
    var networkAuthKey = ""
    var networkBT: BondtunTunnelConfig?
    var networkGateway: String?

    // The hello loop (TunnelNetwork, another file) reaches the private engine
    // and relays only through these — `private` keeps them to this file.
    var networkConnected: Bool { engine != nil }
    /// Any thread: the list is kept behind its own lock (RelayManager), so
    /// it's read here directly, not through a hop to the tick thread that
    /// would run after this returned.
    func networkLineNames() -> [String] {
        lock.lock()
        let relays = self.relays
        lock.unlock()
        return relays?.lastLineNames ?? []
    }
    func networkApply(_ devices: [NetDevice]) {
        _ = engine?.perform { [weak self] in
            self?.relays?.setNetwork(devices, me: PacketTunnelProvider.networkID)
        }
    }

    override func startTunnel(options: [String: NSObject]?) async throws {
        // The app and the widget say so when they start it; everything else is
        // iOS: Connect On Demand, or the switch in Settings.
        let byYou = options?[TunnelStart.byYou] != nil
        tunnelLog.start(byYou: byYou)
        aliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { return }
                self?.tunnelLog.alive()
            }
        }
        do {
            try await bringUp()
        } catch {
            aliveTask?.cancel()
            if error is CancellationError { throw error }   // stopTunnel logs it
            tunnelLog.end(.failed, error.localizedDescription)
            guard !byYou, await holdDirect(after: error) else { throw error }
        }
    }

    /// A start by iOS that can't work right now (the server refused it, no
    /// lines turned on, the key still locked after a restart). Failing it
    /// would have Connect On Demand start it again at once, over and over,
    /// with every app's traffic held in between. So the tunnel comes up empty
    /// (traffic goes direct) and tries again in half a minute. Only with
    /// go-direct-after on; the kill switch keeps traffic blocked.
    private func holdDirect(after error: Error) async -> Bool {
        let proto = protocolConfiguration as? NETunnelProviderProtocol
        guard ProtectionSettings(providerConfiguration: proto?.providerConfiguration).goDirectAfterSec > 0 else { return false }
        do {
            try await setTunnelNetworkSettings(Self.makeDirectSettings(from: nil, server: resolvedIP))
        } catch {
            return false
        }
        log.notice("[fallback] start failed (\(error.localizedDescription, privacy: .public)): traffic goes direct, next try in \(Self.retrySeconds, privacy: .public) s")
        startProblem.value = error.localizedDescription
        retryTask = Task { [weak self] in
            // the start has to be done before iOS takes "reconnecting"
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.reasserting = true
            try? await Task.sleep(nanoseconds: Self.retrySeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.tearDown()
            self.cancelTunnelWithError(error)
        }
        return true
    }

    private static let retrySeconds: UInt64 = 30

    private func bringUp() async throws {
        let proto = self.protocolConfiguration as? NETunnelProviderProtocol
        let providerConfig = proto?.providerConfiguration
        let authKey: String
        do {
            authKey = try PSKStore.load(proto?.passwordReference)
        } catch {
            throw NSError(domain: "org.mqvpn.app", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "access key unavailable — unlock the device and retry"])
        }
        guard let server = ServerSettings(providerConfiguration: providerConfig,
                                          authKey: authKey) else {
            throw NSError(domain: "org.mqvpn.app", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "server not configured"])
        }
        let reorder = ReorderSettings(providerConfiguration: providerConfig) ?? .disabled
        let hybrid = HybridSettings(providerConfiguration: providerConfig) ?? .disabled
        let split = SplitSettings(providerConfiguration: providerConfig)
        let protection = ProtectionSettings(providerConfiguration: providerConfig)
        let packetSize = PacketSizeSettings(providerConfiguration: providerConfig)
        let policy = PathPolicy(providerConfiguration: providerConfig)
        let bt = BondtunTunnelConfig(providerConfiguration: providerConfig)
        let tuning = EngineTuning(providerConfiguration: providerConfig)
        allowIPv6 = tuning.ipv6
        // Bondtun: a device may bond only lines other devices share (e.g. the
        // iPad using only the S26's lines, skipping the S26's own VPN).
        guard policy.anyEnabled || (bt.borrowLines && bt.relayToken != nil) else {
            throw NSError(domain: "org.mqvpn.app", code: 13,
                          userInfo: [NSLocalizedDescriptionKey: "no lines turned on: turn on Wi-Fi or Cellular in Lines, or set a team key to use shared lines"])
        }
        guard let resolved = await Task.detached(priority: .userInitiated, operation: {
            resolveServer(server.host, server.port)
        }).value, let resolvedIP = resolved.ipString else {
            throw NSError(domain: "org.mqvpn.app", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "server unresolved: \(server.host)"])
        }
        self.resolvedIP = resolvedIP
        await loadBackup(providerConfig, main: Server(name: "", settings: server, addr: resolved, ip: resolvedIP))
        let serverIPs = Set([resolvedIP] + servers.map(\.ip))
        // Rules: resolve rule names once, now, over the normal network.
        let named = await Task.detached(priority: .userInitiated) {
            (BondtunRules.resolve(bt.directDomains), BondtunRules.resolve(bt.rejectDomains))
        }.value
        var direct = AppleRanges.completed(bt.directCIDRs).compactMap(IPRange.init(cidr:)) + named.0.ranges
        // never route the exit server itself around the tunnel twice
        direct.removeAll { !$0.v6 && $0.prefix == 32 && serverIPs.contains($0.addressString) }
        let routes = BondtunRules.routes(direct)
        directV4 = routes.v4
        directV6 = routes.v6
        // Wi-Fi Aware links run on link-local IPv6 addresses. The tunnel's IPv6
        // default route may take those too, and can never carry them, so they
        // stay out while lines over Wi-Fi Aware are on. Not shown to be needed.
        if bt.awareLines != nil {
            directV6.append(NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10))
        }
        dnsServers = bt.dns.isEmpty ? ["1.1.1.1", "1.0.0.1"] : bt.dns
        let names = DirectNames(rules: bt.directSuffixes, never: serverIPs.union(dnsServers),
                                saved: DirectNames.load(), now: Date().timeIntervalSince1970,
                                save: DirectNames.store)
        directNames = names
        blockFilter = BlockFilter(bt.rejectCIDRs.compactMap(IPRange.init(cidr:)) + named.1.ranges)
        let unresolved = named.0.failed + named.1.failed
        let resolveNote: String? = unresolved.isEmpty ? nil
            : "Couldn't look up: " + unresolved.prefix(4).joined(separator: ", ")
        let directCount = direct.count
        let filter = blockFilter
        // What iOS really allows this tunnel: 50 MB unless an entitlement
        // (increased-memory-limit on the tunnel's App ID) raised it. The
        // guard follows it unless the profile sets one.
        let iosLimit = MemoryBrake.limitMB()
        let guardMB = tuning.memoryGuardMB ?? EngineTuning.defaultMemoryGuardMB(limitMB: iosLimit)
        let limitText = iosLimit.map { String(format: "%.0f MB", $0) } ?? "unknown"
        log.notice("[bondtun] memory: iOS limit \(limitText, privacy: .public), guard \(guardMB, privacy: .public) MB")
        memoryBrake = MemoryBrake(guardMB: guardMB, iosLimitMB: iosLimit)
        let brake = memoryBrake
        return try await withCheckedThrowingContinuation { cont in
            // (1) Terminal check + continuation registration, one critical
            // section (D8): a stopRequested that already ran turned the
            // coordinator terminal (seen here — resume and bail); one that
            // runs later resumes the registered continuation through
            // failStart(.cancelled).
            lock.lock()
            if coordinator.phase == .terminal {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            coordinator = Coordinator(reconnectEnabled: protection.reconnects,
                                      holdOnFailure: protection.killSwitch,
                                      goDirect: protection.goDirectAfterSec > 0)
            goDirectAfterSec = protection.goDirectAfterSec
            startContinuation = cont
            lock.unlock()

            // (2) Locals, not properties (D6 rule 4): nothing below reads
            // self.engine & co. until the publish in (3).
            let engine = MqvpnEngine()
            let picks = LinkPicks.atStart(providerConfig)
            let binder = PathBinder(engine: engine, policy: policy, usesBackupPaths: split.usesBackupPaths,
                                    bluetooth: bt.bluetooth && picks.usesOtherLines)
            let metrics = GateMetrics(engine: engine, binder: binder)
            let snapshot = SnapshotCache(engine: engine, binder: binder)
            let relays = RelayManager(engine: engine, config: bt, picks: picks,
                                      borrowedAsBackup: split.usesBackupPaths)
            snapshot.relays = relays
            // On a lender's hotspot (the S26's), traffic rides the borrowed
            // line, not the Wi-Fi: no carrier-counted hotspot data.
            binder.holdsBluetooth = { [weak relays] name in relays?.holdsBluetooth(interface: name) ?? false }
            binder.holdsWifi = { [weak relays] gw in relays?.holdsWifi(gateway: gw) ?? false }
            binder.setPriorities { picks.priority($0.rawValue) }
            relays.wifiGateway = { [weak binder] in binder?.wifiGateway }
            snapshot.directRoutes = directCount
            snapshot.resolveNote = resolveNote
            snapshot.blockedPackets = { filter.dropped }
            snapshot.memory = brake
            snapshot.tunnelLog = tunnelLog
            snapshot.onBackup = { [weak self] in
                guard let self, self.serverSwitch.onBackup else { return nil }
                return self.servers.last?.name
            }

            engine.onTunOutput = { [weak self] data in
                names.look(at: data)
                // NEPacketTunnelFlow requires a protocol family per packet;
                // the library hands us raw IP bytes, so derive it from the
                // version nibble.
                let proto: NSNumber = (data.first ?? 0) >> 4 == 6 ? NSNumber(value: AF_INET6)
                                                                  : NSNumber(value: AF_INET)
                self?.packetFlow.writePackets([data], withProtocols: [proto])
            }
            engine.onTunnelConfig = { [weak self] info in
                self?.feed(.configReady(info), engine: engine,
                           metrics: metrics, snapshot: snapshot)
            }
            engine.onTunnelClosed = { [weak self] reason in
                guard let self else { return }
                if self.turnedAway(reason, engine: engine, metrics: metrics, snapshot: snapshot) { return }
                self.feed(.closed(reason: reason), engine: engine,
                          metrics: metrics, snapshot: snapshot)
            }
            engine.onStartFailed = { [weak self] code in
                self?.feed(.startFailed(code: code), engine: engine,
                           metrics: metrics, snapshot: snapshot)
            }
            // Path ledger corruption (the library does not know a handle we
            // hold): the session ends like an engine-side close.
            engine.onLedgerCorruption = { [weak self] in
                self?.feed(.closed(reason: Int32(MQVPN_ERR_ENGINE.rawValue)), engine: engine,
                           metrics: metrics, snapshot: snapshot)
            }
            // Redundant trigger for path lifecycle: NWPathMonitor updates
            // have been observed to arrive minutes late inside the provider;
            // NEProvider.defaultPath is an independent KVO channel. Only the
            // TRIGGER is independent — the binder probes fresh state itself.
            let observation = observe(\.defaultPath) { [weak self] _, _ in
                guard self != nil else { return }
                engine.perform { binder.reconcile() }
            }
            engine.start(server: server, reorder: reorder, hybrid: hybrid,
                         split: split, protection: protection, packetSize: packetSize,
                         bondtun: bt, tuning: tuning, serverAddr: resolved)
            binder.start()
            relays.start()

            // (3) Publish, or fold the locals if a stop or failure already
            // turned the coordinator terminal (D8). Every input that leaves
            // .starting emits failStart, so the continuation is resolved on
            // both branches. The fold runs on the tick thread (alive:
            // engine.start() returned) and is best-effort: no STOP markers,
            // no waiting — NE may kill the process before it finishes.
            lock.lock()
            if coordinator.phase == .terminal {
                lock.unlock()
                engine.perform {
                    TeardownSequence.run(
                        detach: {
                            engine.onTunnelClosed = nil
                            engine.onTunnelConfig = nil
                            engine.onTunOutput = nil
                            engine.onStartFailed = nil
                            engine.onLedgerCorruption = nil
                            observation.invalidate()
                        },
                        disconnect: { engine.disconnect() },
                        resolveStart: {},
                        stopPaths: { done in relays.stop { binder.stop(completion: done) } },
                        destroy: { engine.destroy() },
                        complete: {})
                }
                return
            }
            self.engine = engine
            self.binder = binder
            self.metrics = metrics
            self.snapshot = snapshot
            self.relays = relays
            self.defaultPathObservation = observation
            self.networkAuthKey = authKey
            self.networkBT = bt
            published = true
            lock.unlock()
            // A server that never answers must not hold the start (and with
            // it every app's traffic) forever: go-direct-after counts from here.
            engine.perform { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let starting = self.coordinator.phase == .starting
                self.lock.unlock()
                if starting { self.armFallback(engine: engine, metrics: metrics, snapshot: snapshot) }
                self.startServerSwitch(engine: engine)
            }
        }
    }

    // MARK: the backup server

    /// Any failure here only means no backup this time.
    private func loadBackup(_ providerConfig: [String: Any]?, main: Server) async {
        servers = []
        guard let backup = BackupServerSettings(providerConfiguration: providerConfig),
              ProtectionSettings(providerConfiguration: providerConfig).reconnects else { return }
        guard let key = try? PSKStore.load(backup.keyRef) else {
            log.error("[backup] its key can't be read: no backup server this time")
            return
        }
        let b = backup.server
        guard let addr = await Task.detached(priority: .userInitiated, operation: { resolveServer(b.host, b.port) }).value,
              let ip = addr.ipString else {
            log.error("[backup] its address can't be found: no backup server this time")
            return
        }
        let settings = ServerSettings(host: b.host, port: b.port, serverName: b.serverName, authKey: key,
                                      insecure: b.insecure, pin: b.pin)
        servers = [main, Server(name: backup.name, settings: settings, addr: addr, ip: ip)]
    }

    /// Tick thread.
    private func startServerSwitch(engine: MqvpnEngine) {
        guard servers.count == 2, switchTimer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            let now = Self.nowMs()
            let line = engine.paths().contains { $0.status != MQVPN_PATH_CLOSED }
            if self.serverSwitch.isDue(now: now, waiting: self.isWaiting, hasLine: line) { _ = self.tryOtherServer(engine) }
        }
        RunLoop.current.add(t, forMode: .default)
        switchTimer = t
    }

    /// No connection: a start or a reconnect is under way.
    private var isWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return coordinator.phase == .starting || coordinator.phase == .reasserting
    }

    /// Tick thread, never from an engine callback.
    private func tryOtherServer(_ engine: MqvpnEngine) -> Bool {
        let to = servers[serverSwitch.onBackup ? 0 : 1]
        guard engine.switchServer(to.settings, to.addr) else { return false }
        serverSwitch.switched(now: Self.nowMs())
        resolvedIP = to.ip
        networkAuthKey = to.settings.authKey
        log.notice("[backup] no answer: trying the \(self.serverSwitch.onBackup ? "backup" : "main", privacy: .public) server")
        return true
    }

    /// The server in use won't have this device (its certificate or key is
    /// wrong, a core close that would end the tunnel). With another one to
    /// try, the tunnel goes there instead. Inside an engine callback, so the
    /// switch waits for the next turn.
    private func turnedAway(_ reason: Int32, engine: MqvpnEngine, metrics: GateMetrics?, snapshot: SnapshotCache?) -> Bool {
        guard servers.count == 2, reason != -10, reason != Int32(MQVPN_ERR_ENGINE.rawValue) else { return false }
        lock.lock()
        let phase = coordinator.phase
        lock.unlock()
        // -6 while reconnecting is a connection that broke off, not a refusal
        guard phase == .starting || (phase == .reasserting && reason != -6), serverSwitch.canSwitch else { return false }
        serverSwitch.wasRefused()
        return engine.perform { [weak self] in
            guard let self else { return }
            let went = self.tryOtherServer(engine)
            self.feed(.closed(reason: went ? -10 : reason), engine: engine, metrics: metrics, snapshot: snapshot)
        }
    }

    /// Connected: says so when it's another server than last time.
    private func logServer() {
        guard serverSwitch.onBackup != loggedBackup else { return }
        loggedBackup = serverSwitch.onBackup
        tunnelLog.add(loggedBackup ? .toBackup : .toMain, loggedBackup ? servers.last?.name ?? "" : "")
    }

    private static func nowMs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }

    /// Adapter entry (D6 rule 1): input under the lock, actions outside it.
    /// The session objects arrive as parameters so pre-publish closures
    /// never read the nil properties (D6 rule 4).
    private func feed(_ input: Coordinator.Input, engine: MqvpnEngine?,
                      metrics: GateMetrics?, snapshot: SnapshotCache?) {
        lock.lock()
        let actions = coordinator.handle(input)
        lock.unlock()
        for action in actions {
            run(action, engine: engine, metrics: metrics, snapshot: snapshot)
        }
    }

    /// Actions run on the thread that fed the input (D6 rule 2); the ones
    /// that touch the engine are only emitted for settingsApplied, whose
    /// completion hops through engine.perform first.
    private func run(_ action: Coordinator.Action, engine: MqvpnEngine?,
                     metrics: GateMetrics?, snapshot: SnapshotCache?) {
        switch action {
        case .applySettings(let info):
            lastInfo = info
            // Super network: the gateway is the first host of our tunnel /24;
            // start the hello loop (idempotent) now that we have an address.
            networkGateway = Self.gateway(fromAssignedIP: MqvpnEngine.ip4String(info.assigned_ip))
            startNetworkLoop()
            // tunnelRemoteAddress must be an IP literal (NE rejects
            // hostnames); the engine/TLS side still gets server.host/SNI.
            // The rules' routes, and what DNS answers added since the last time.
            let noted = BondtunRules.routes((directNames?.addresses ?? []).compactMap(IPRange.init(cidr:)))
            let direct4 = directV4 + noted.v4.filter { n in
                !directV4.contains { $0.destinationAddress == n.destinationAddress }
            }
            let direct6 = directV6 + noted.v6.filter { n in
                !directV6.contains { $0.destinationAddress == n.destinationAddress }
            }
            let settings = Self.makeSettings(from: info, server: resolvedIP, directV4: direct4,
                                             directV6: direct6, dns: dnsServers, ipv6: allowIPv6)
            setTunnelNetworkSettings(settings) { [weak self] err in
                // Faxe Tun: if iOS refuses the bigger tunnel, try once more at
                // 1280. The engine copes with any size: lane TCP follows the
                // phone's packet size and the rest is split or told to shrink.
                if let err, info.mtu > 1500, let self {
                    log.error("[faxe] iOS refused a \(info.mtu)-byte tunnel: \(err.localizedDescription, privacy: .public); using 1280")
                    var small = info
                    small.mtu = 1280
                    let retry = Self.makeSettings(from: small, server: self.resolvedIP, directV4: direct4,
                                                  directV6: direct6, dns: self.dnsServers, ipv6: self.allowIPv6)
                    self.setTunnelNetworkSettings(retry) { [weak self] err2 in
                        engine?.perform {
                            self?.feed(.settingsApplied(err2), engine: engine,
                                       metrics: metrics, snapshot: snapshot)
                        }
                    }
                    return
                }
                engine?.perform {
                    self?.feed(.settingsApplied(err), engine: engine,
                               metrics: metrics, snapshot: snapshot)
                }
            }
        case .tunActive:
            engine?.tunActive()   // opens TUN + drives state 3->4
        case .resumeStart:
            // Tick thread. Only this action arms the read loop and the
            // collectors — exitReasserting must not double-arm (D6 rule 3).
            fallbackTask?.cancel()
            fallbackTask = nil
            tunnelLog.add(.connected)
            logServer()
            takeContinuation()?.resume()
            if let engine { readLoop(engine) }
            #if DEBUG
            metrics?.start()      // 10s cadence os_log dumps for the device gates
            #endif
            snapshot?.start()     // 1s cadence app-facing cache
        case .startDirect:
            // Tick thread. The start is done as far as iOS goes; the core
            // keeps trying, and its first connection puts the routes in.
            takeContinuation()?.resume()
            if let engine { readLoop(engine) }
            snapshot?.start()
            // iOS takes "reconnecting" only once the start is done. On the
            // tick thread, like exitReasserting, so the two can't cross.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                engine?.perform {
                    guard let self else { return }
                    self.lock.lock()
                    let waiting = self.coordinator.phase == .reasserting
                    self.lock.unlock()
                    if waiting { self.reasserting = true }
                }
            }
        case .failStart(let failure):
            takeContinuation()?.resume(throwing: Self.error(from: failure))
        case .enterReasserting:
            reasserting = true
            tunnelLog.add(.serverLost, linesNow())
            armFallback(engine: engine, metrics: metrics, snapshot: snapshot)
        case .exitReasserting:
            reasserting = false
            if serverSwitch.onBackup == loggedBackup { tunnelLog.add(.serverBack) }
            logServer()
            fallbackTask?.cancel()
            fallbackTask = nil
        case .applyDirect:
            log.notice("[fallback] server unreachable for \(self.goDirectAfterSec, privacy: .public) s: traffic goes direct until it's back")
            setTunnelNetworkSettings(Self.makeDirectSettings(from: lastInfo, server: resolvedIP)) { [weak self] err in
                if let err { log.error("[fallback] iOS refused the direct settings: \(err.localizedDescription, privacy: .public)") }
                engine?.perform {
                    if err == nil { self?.tunnelLog.add(.wentDirect, self?.linesNow() ?? "") }
                    self?.feed(.directApplied(err), engine: engine, metrics: metrics, snapshot: snapshot)
                }
            }
        case .cancelTunnel(let failure):
            let error = Self.error(from: failure)
            aliveTask?.cancel()
            tunnelLog.end(.failed, error.localizedDescription)
            cancelTunnelWithError(error)
        }
    }

    /// Resume-once: the continuation leaves under the same lock the
    /// coordinator runs under, so failStart/resumeStart can never both get
    /// it. nil (already taken, or stop resolved it via (1)) is a no-op.
    private func takeContinuation() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let c = startContinuation
        startContinuation = nil
        return c
    }

    private static func error(from failure: StartFailure) -> Error {
        switch failure {
        case .core(let code):
            // -4 == MQVPN_ERR_TLS: name it so the dashboard's failure line
            // is recognizably TLS (gate G-t1).
            let msg = code == -4 ? "TLS certificate rejected" : "tunnel closed"
            return NSError(domain: "org.mqvpn.app", code: Int(code),
                           userInfo: [NSLocalizedDescriptionKey: msg])
        case .local(let code):
            return NSError(domain: "org.mqvpn.app", code: Int(code),
                           userInfo: [NSLocalizedDescriptionKey: "engine start failed"])
        case .settings(let err):
            return err
        case .cancelled:
            return CancellationError()
        }
    }

    /// readPackets delivers once, so each batch re-arms the read, but only
    /// after the tick thread fed it (under backpressure, once the core took
    /// the rest): the TUN is read no faster than the core takes packets. A
    /// refused hop (thread gone) ends the loop.
    private func readLoop(_ engine: MqvpnEngine) {
        packetFlow.readPackets { [weak self] packets, _ in
            engine.perform {
                // weak engine: the engine holds this closure while it waits
                // Bondtun "Block" rules: dropped here, before the engine.
                let kept = self?.blockFilter.keep(packets) ?? packets
                engine.feedTunPackets(kept) { [weak engine = engine] in
                    guard let engine, let self else { return }
                    // Memory guard: at the guard and climbing, the next read
                    // waits while what is held drains.
                    let wait = self.memoryBrake.nextWait()
                    if wait > 0 {
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) {
                            [weak self, weak engine] in
                            if let self, let engine { self.readLoop(engine) }
                        }
                    } else {
                        self.readLoop(engine)
                    }
                }
            }
        }
    }

    static func makeSettings(from info: mqvpn_tunnel_info_t, server: String,
                             directV4: [NEIPv4Route] = [], directV6: [NEIPv6Route] = [],
                             dns: [String] = ["1.1.1.1", "8.8.8.8"],
                             ipv6: Bool = true) -> NEPacketTunnelNetworkSettings {
        let s = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: server)
        let v4 = NEIPv4Settings(
            addresses: [MqvpnEngine.ip4String(info.assigned_ip)],
            subnetMasks: [Self.prefixToMask(info.assigned_prefix)])
        v4.includedRoutes = [NEIPv4Route.default()]
        // Bondtun "Go direct" rules: these ranges use the phone's normal network.
        if !directV4.isEmpty { v4.excludedRoutes = directV4 }
        s.ipv4Settings = v4
        s.mtu = NSNumber(value: info.mtu)
        // The tunnel protocol does not carry DNS servers; like the Android
        // client (which takes DNS from app-side config), the platform layer
        // must supply resolvers. Without dnsSettings the phone keeps sending
        // queries to its WiFi LAN resolver, which the full-tunnel default
        // route captures and the server NATs to an unroutable private
        // address — name resolution dies and every app looks offline.
        s.dnsSettings = NEDNSSettings(servers: dns)
        // Always claim the v6 default route so no v6 traffic bypasses the
        // tunnel. Unassigned: placeholder ULA — a blackhole (the core drops
        // v6 TUN ingress when no v6 address was assigned).
        // Profile ipv6 = false: the server's IPv6 address is not used either.
        let v6 = ipv6 ? MqvpnEngine.assignedV6(info) : nil
        let v6s = NEIPv6Settings(addresses: [v6?.ip ?? "fd76:7670:6e00::2"],
                                 networkPrefixLengths: [NSNumber(value: v6?.prefix ?? 64)])
        v6s.includedRoutes = [NEIPv6Route.default()]
        if !directV6.isEmpty { v6s.excludedRoutes = directV6 }
        s.ipv6Settings = v6s
        return s
    }

    /// While the server can't be reached (go-direct-after): the tunnel keeps
    /// its address but no routes and no DNS, so traffic goes direct. The
    /// next connection's settings put the routes back.
    /// nil: never connected yet, so a documentation address (RFC 5737) that
    /// nothing uses stands in.
    static func makeDirectSettings(from info: mqvpn_tunnel_info_t?, server: String) -> NEPacketTunnelNetworkSettings {
        let s = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: server.isEmpty ? "192.0.2.1" : server)
        let v4 = NEIPv4Settings(addresses: [info.map { MqvpnEngine.ip4String($0.assigned_ip) } ?? "192.0.2.2"],
                                subnetMasks: [Self.prefixToMask(info?.assigned_prefix ?? 32)])
        v4.includedRoutes = []
        s.ipv4Settings = v4
        s.mtu = NSNumber(value: info?.mtu ?? 1280)
        return s
    }

    /// Reasserting (or a start) began: once it has lasted go-direct-after, ask the
    /// coordinator to go direct, and again every 5 s while it can't yet (a
    /// reconnect's settings were being applied) until the tunnel is back.
    private func armFallback(engine: MqvpnEngine?, metrics: GateMetrics?, snapshot: SnapshotCache?) {
        guard goDirectAfterSec > 0, fallbackTask == nil else { return }
        let first = EngineTuning.rate(goDirectAfterSec, times: 1_000_000_000)
        fallbackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: first)
            while !Task.isCancelled {
                guard let self else { return }
                self.lock.lock()
                let phase = self.coordinator.phase
                let waiting = (phase == .reasserting || phase == .starting) && !self.coordinator.direct
                self.lock.unlock()
                if !waiting { break }
                engine?.perform { [weak self] in
                    self?.feed(.fallbackDue, engine: engine, metrics: metrics, snapshot: snapshot)
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// The device's own networks at this moment: with none, it was its
    /// signal; with some, the server or the way to it. Tick thread. From the
    /// binder, not the engine: this also runs inside the engine's callbacks.
    private func linesNow() -> String {
        var names = Set((binder?.pathKinds() ?? [:]).values.map { $0 == .wifi ? "Wi-Fi" : "cellular" }).sorted()
        if binder?.bluetoothInterface != nil { names.append("Bluetooth") }
        return names.isEmpty ? "This device had no line of its own"
                             : "This device still had " + names.joined(separator: " and ")
    }

    static func prefixToMask(_ prefix: UInt8) -> String {
        let m: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - UInt32(prefix))
        return "\((m >> 24) & 255).\((m >> 16) & 255).\((m >> 8) & 255).\(m & 255)"
    }

    /// Command-agnostic snapshot request (future commands are YAGNI): any
    /// message returns the latest cached snapshot. Runs on an arbitrary NE
    /// thread, so it MUST NOT touch the engine (its accessors are
    /// tick-thread-confined) — it only reads the lock-guarded cache and
    /// serializes. A missing cache or encode failure yields nil, which the
    /// app renders as "no data".
    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        // More → Switches → Wi-Fi Aware test: runs only when asked for there.
        if let ask = AwareAsk.decode(messageData) {
            guard #available(iOS 26.0, *) else {
                completionHandler?(nil)
                return
            }
            Task { completionHandler?(await AwareLinkTest.shared.handle(ask, place: "Tunnel").encode()) }
            return
        }
        // Test mode: the numbers to use now, on the tunnel's thread, without reconnecting.
        if let live = TestModeMessage.decode(messageData) {
            guard let engine, engine.perform({ engine.applyLive(live) }) else {
                completionHandler?(nil)
                return
            }
            completionHandler?(Data("ok".utf8))
            return
        }
        // A link switched on or off by hand; kept for the next start too.
        if let picks = LinkPicks.decodeMessage(messageData) {
            picks.save()
            let ok = engine?.perform { [weak self] in
                self?.binder?.setPriorities { picks.priority($0.rawValue) }
                self?.relays?.setPicks(picks)
            } ?? false
            completionHandler?(ok ? Data("ok".utf8) : nil)
            return
        }
        // The super-network hello now runs inside this extension (see
        // TunnelNetwork), so the app no longer sends peer lists here.
        if let problem = startProblem.value {
            var x = BondtunExtras()
            x.events = tunnelLog.events
            x.startProblem = problem
            let held = TunnelSnapshot(timestamp: Date().timeIntervalSince1970, clientState: 0,
                                      connectedSince: nil, paths: [], seq: 1, reorderConfigured: false,
                                      reorder: nil, tunnel: nil, stats: nil, bootId: 0, extras: x)
            completionHandler?(try? ProviderMessage.encode(held))
            return
        }
        completionHandler?(snapshot?.read(request: SnapshotRequest.decode(messageData)))
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        log.notice("GATE| STOP_BEGIN")
        retryTask?.cancel()
        aliveTask?.cancel()
        tunnelLog.end(.stopped, Self.why(reason))
        await tearDown()
    }

    private static func why(_ reason: NEProviderStopReason) -> String {
        switch reason {
        case .userInitiated: return "In Bondtun, its widget or Settings"
        case .noNetworkAvailable: return "No network"
        case .unrecoverableNetworkChange: return "The network changed"
        case .providerDisabled, .configurationDisabled: return "Another VPN was turned on, or Bondtun was switched off in Settings"
        case .configurationRemoved: return "Bondtun's VPN was removed from Settings"
        case .superceded: return "Another VPN took over"
        case .sleep: return "The device went to sleep"
        case .appUpdate: return "Bondtun was updated"
        default: return "iOS reason \(reason.rawValue)"
        }
    }

    private func tearDown() async {
        stopNetworkLoop()
        fallbackTask?.cancel()
        fallbackTask = nil
        lock.lock()
        guard published else {
            // Pre-publish stop: there is nothing to tear down here —
            // startTunnel's (3) folds its locals when it sees the terminal
            // phase. stopRequested resolves a registered continuation via
            // failStart(.cancelled); an unregistered one is resumed by (1).
            let actions = coordinator.handle(.stopRequested)
            lock.unlock()
            for action in actions {
                run(action, engine: nil, metrics: nil, snapshot: nil)
            }
            log.notice("GATE| STOP_FINISHED")
            return
        }
        lock.unlock()
        guard let engine, let binder else { return }   // published ⇒ non-nil
        let relays = self.relays
        await withCheckedContinuation { cont in
            // A refused hop (tick thread already gone) must still let the
            // stop finish: a stopTunnel that never returns leaves iOS stuck
            // on "Disconnecting" with the tunnel's routes and DNS in place.
            let once = OnceFlag()
            let finish = { if once.take() { cont.resume() } }
            let accepted = engine.perform { [weak self] in
                TeardownSequence.run(
                    detach: {
                        self?.switchTimer?.invalidate()
                        self?.switchTimer = nil
                        // Callbacks off first: disconnect fires tunnel_closed
                        // synchronously and must not re-enter the adapter.
                        engine.onTunnelClosed = nil
                        engine.onTunnelConfig = nil
                        engine.onTunOutput = nil
                        engine.onStartFailed = nil
                        engine.onLedgerCorruption = nil
                        self?.defaultPathObservation?.invalidate()
                    },
                    disconnect: { engine.disconnect() },
                    resolveStart: {
                        // After the CONNECTION_CLOSE went out (D8 step 3):
                        // resolves a still-pending start; a post-start stop
                        // is a silent terminal transition.
                        self?.feed(.stopRequested, engine: engine,
                                   metrics: nil, snapshot: nil)
                    },
                    stopPaths: { done in
                        if let relays {
                            relays.stop { binder.stop(completion: done) }
                        } else {
                            binder.stop(completion: done)
                        }
                        log.notice("GATE| STOP_DISPATCHED")
                    },
                    destroy: { engine.destroy() },
                    complete: {
                        log.notice("GATE| STOP_FINISHED")
                        finish()
                    })
            }
            if !accepted {
                log.error("GATE| STOP: tick thread gone, finishing the stop without teardown")
                finish()
                return
            }
            // A path or relay release that never reports back would hold the
            // stop forever: give the teardown a few seconds, then let iOS
            // take the tunnel down anyway (the process ends right after).
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.stopDeadline) {
                if once.take() {
                    log.error("GATE| STOP_TIMEOUT: teardown still running after \(Self.stopDeadline, privacy: .public) s; finishing the stop")
                    cont.resume()
                }
            }
        }
    }

    /// Longest stopTunnel waits for the orderly teardown.
    static let stopDeadline: TimeInterval = 6
}
