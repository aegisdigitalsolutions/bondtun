// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 mp0rta and mqvpn contributors

import Foundation

/// Why a tunnel start attempt failed (spec D6). Equatable compares
/// `.settings` payloads as NSError (domain+code), which is what the host
/// tests need.
enum StartFailure: Equatable {
    case core(Int32)      // tunnel_closed reason from the library
    case local(Int32)     // engine-local failure (client_new / connect)
    case settings(Error)  // setTunnelNetworkSettings error
    case cancelled        // stopTunnel arrived before start resolved

    static func == (l: StartFailure, r: StartFailure) -> Bool {
        switch (l, r) {
        case let (.core(a), .core(b)): return a == b
        case let (.local(a), .local(b)): return a == b
        case let (.settings(a), .settings(b)): return (a as NSError) == (b as NSError)
        case (.cancelled, .cancelled): return true
        default: return false
        }
    }
}

/// Value-type state machine for the tunnel session lifecycle (spec D6).
/// Foundation-only. `Info` is the tunnel-config payload
/// (`mqvpn_tunnel_info_t` in the provider; anything Equatable in tests).
/// The provider is an adapter: it feeds inputs under its lock and executes
/// the returned actions outside it.
struct TunnelSessionCoordinator<Info> {
    enum Phase: Equatable { case starting, established, reasserting, terminal }
    enum Apply { case idle, applying(pending: Info?, stale: Bool) }

    enum Input {
        case configReady(Info)        // tunnel_config_ready (fires per connection)
        case settingsApplied(Error?)  // setTunnelNetworkSettings completion
        case closed(reason: Int32)    // tunnel_closed
        case startFailed(code: Int32) // engine-local failure channel
        case stopRequested            // stopTunnel
        case fallbackDue              // go-direct-after without the server: go direct
        case directApplied(Error?)    // the direct settings' completion
    }

    enum Action {
        case applySettings(Info)
        case tunActive
        case resumeStart              // resolve startTunnel + arm readLoop/collectors
        case failStart(StartFailure)  // resolve startTunnel as failed
        /// The server never answered this start, and the direct settings are
        /// in: the start counts as done (reasserting), so apps get the
        /// normal network while the core keeps trying.
        case startDirect
        case enterReasserting
        case exitReasserting
        case cancelTunnel(StartFailure)
        /// Settings without the tunnel's routes: traffic goes direct while
        /// the server can't be reached (profile go-direct-after).
        case applyDirect
    }

    /// tunnel_closed reasons the session survives (the core reconnects):
    /// MQVPN_ERR_CLOSED (-10) and MQVPN_ERR_PROTOCOL (-6; a disconnect
    /// during a reconnect's CONNECT-IP surfaces as PROTOCOL). Hardcoded —
    /// Shared/ compiles without the C module; T5 pins the values.
    private static var transientReasons: Set<Int32> { [-10, -6] }

    /// False when the session does not reconnect (ProtectionSettings.reconnects):
    /// any close after establishment ends it. Pre-establishment closes are
    /// unaffected.
    private let reconnectEnabled: Bool

    /// Kill switch: once established the session never ends itself. A
    /// failure that would cancel the tunnel holds it in reasserting instead —
    /// the applied settings and routes stay, so traffic is blocked rather
    /// than leaked — until stopTunnel. Pre-establishment failures still fail
    /// the start (nothing was protected yet).
    private let holdOnFailure: Bool

    /// Server down (profile go-direct-after, never with the kill switch):
    /// once reasserting has lasted that long, traffic goes direct until the
    /// next connection's settings put the tunnel's routes back. A start that
    /// gets no answer that long does the same: with Connect On Demand, iOS
    /// holds every app's traffic until the start is done, so waiting for a
    /// dead server would leave the phone with no internet.
    private let goDirect: Bool
    /// The direct settings are in place (or being applied).
    private(set) var direct = false

    /// A first connection that dies before it is up (MQVPN_ERR_CLOSED: the
    /// core's 5 s handshake watchdog gave up on the line it started on)
    /// never fails the start: the core reconnects on the NEXT line (it
    /// rotates the handshake line on every reconnect) and keeps going round
    /// them, so the tunnel comes up on any Wi-Fi or cellular that reaches the
    /// server, whichever one the phone happens to be joined to. (It used to
    /// give up after 4 tries: on a Wi-Fi with no internet behind it, or a
    /// slow one, the tunnel wouldn't start at all.) A refusal by the server
    /// (-6, -4, -5) still fails at once: retrying can't change it.
    private(set) var startCloses = 0

    init(reconnectEnabled: Bool = true, holdOnFailure: Bool = false, goDirect: Bool = false) {
        self.reconnectEnabled = reconnectEnabled
        self.holdOnFailure = holdOnFailure
        self.goDirect = goDirect && !holdOnFailure
    }

    private func transient(reason: Int32) -> Bool {
        reconnectEnabled && Self.transientReasons.contains(reason)
    }

    /// The post-establishment end of the session: cancel, or hold under the
    /// kill switch. Callers have already settled `apply`.
    private mutating func endEstablished(_ failure: StartFailure) -> [Action] {
        guard holdOnFailure else {
            phase = .terminal
            return [.cancelTunnel(failure)]
        }
        let entering = phase == .established
        phase = .reasserting
        return entering ? [.enterReasserting] : []
    }

    private(set) var phase: Phase = .starting
    private(set) var apply: Apply = .idle

    mutating func handle(_ input: Input) -> [Action] {
        if phase == .terminal { return [] }
        switch input {
        case .configReady(let info):
            switch apply {
            case .idle:
                apply = .applying(pending: nil, stale: false)
                return [.applySettings(info)]
            case .applying(_, let stale):
                // A reconnect completed while an apply is in flight; the new
                // connection's config supersedes any queued one.
                apply = .applying(pending: info, stale: stale)
                return []
            }

        case .settingsApplied(nil):
            switch apply {
            case .idle:
                return []
            case .applying(let pending, true):
                // The connection this apply belonged to is gone: no
                // tunActive, no phase change.
                if let pending {
                    apply = .applying(pending: nil, stale: false)
                    return [.applySettings(pending)]
                }
                apply = .idle
                return []
            case .applying(let pending, false):
                direct = false   // the tunnel's routes are back
                var actions: [Action] = [.tunActive]
                if phase == .starting {
                    phase = .established
                    actions.append(.resumeStart)
                } else if phase == .reasserting {
                    phase = .established
                    actions.append(.exitReasserting)
                }
                if let pending {
                    apply = .applying(pending: nil, stale: false)
                    actions.append(.applySettings(pending))
                } else {
                    apply = .idle
                }
                return actions
            }

        case .settingsApplied(.some(let err)):
            guard case .applying(let pending, _) = apply else { return [] }
            if phase == .starting {
                phase = .terminal
                return [.failStart(.settings(err))]
            }
            // Held: a queued config (a newer connection) is still applied.
            let retry = holdOnFailure ? pending : nil
            apply = retry == nil ? .idle : .applying(pending: nil, stale: false)
            return endEstablished(.settings(err)) + (retry.map { [.applySettings($0)] } ?? [])

        case .closed(let reason):
            if phase == .starting, reconnectEnabled, reason == -10 {
                // The core is already reconnecting on the next line.
                startCloses += 1
                if case .applying = apply { apply = .applying(pending: nil, stale: true) }
                return []
            }
            if phase == .starting {
                phase = .terminal
                return [.failStart(.core(reason))]
            }
            if transient(reason: reason) {
                if case .applying = apply {
                    // The in-flight apply belongs to the dead connection.
                    apply = .applying(pending: nil, stale: true)
                }
                let entering = phase == .established
                phase = .reasserting
                return entering ? [.enterReasserting] : []
            }
            // TLS (-4), AUTH (-5), unknown: fail closed (spec D6 — network
            // fetch is disallowed in SystemTrust, so a TLS failure during
            // reasserting is a certificate problem, not a transient).
            if case .applying = apply {
                apply = .applying(pending: nil, stale: true)
            }
            return endEstablished(.core(reason))

        case .startFailed(let code):
            if phase == .starting {
                phase = .terminal
                return [.failStart(.local(code))]
            }
            return endEstablished(.local(code))

        case .stopRequested:
            let wasStarting = phase == .starting
            phase = .terminal
            return wasStarting ? [.failStart(.cancelled)] : []

        case .fallbackDue:
            // Only without a connection and with nothing being applied: an apply in
            // flight is a connection coming back (or settling), and the
            // provider asks again.
            guard goDirect, phase == .reasserting || phase == .starting, !direct, case .idle = apply else { return [] }
            direct = true
            // stale: its completion never counts as a connection's settings
            apply = .applying(pending: nil, stale: true)
            return [.applyDirect]

        case .directApplied(let err):
            if err != nil { direct = false }   // iOS refused: still waiting for the tunnel
            guard case .applying(let pending, _) = apply else { return [] }
            if let pending {
                // the server came back during the direct apply
                apply = .applying(pending: nil, stale: false)
                return [.applySettings(pending)]
            }
            apply = .idle
            if phase == .starting, direct {
                phase = .reasserting
                return [.startDirect]
            }
            return []
        }
    }
}

extension TunnelSessionCoordinator.Action: Equatable where Info: Equatable {}
