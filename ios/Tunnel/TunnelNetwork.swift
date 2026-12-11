// The super-network hello, run from inside the packet-tunnel extension so it
// keeps going while the app is backgrounded or the screen is locked. The
// container app can't reach the tunnel gateway while iOS suspends it; the
// extension stays alive with the tunnel and reaches the agent through
// createTCPConnectionThroughTunnel. It fetches the device list, points line
// borrowing at the sharing devices, and hands the list to the snapshot so the
// app still shows it.
import Foundation
import NetworkExtension
import UIKit

private struct NetAgentError: Error { let message: String }

extension PacketTunnelProvider {
    /// This device's stable id in the super network (kept by the extension, so
    /// it doesn't change when the app is the one that's asleep).
    static let networkID: String = {
        let d = UserDefaults.standard
        let key = "bondtun.network.id.ext"
        if let id = d.string(forKey: key) { return id }
        let id = "ios-" + UUID().uuidString.lowercased()
        d.set(id, forKey: key)
        return id
    }()

    /// The server's address inside the tunnel: the first host of our /24.
    static func gateway(fromAssignedIP s: String) -> String {
        var parts = s.split(separator: ".").map(String.init)
        if parts.count == 4 { parts[3] = "1" }
        return parts.joined(separator: ".")
    }

    func startNetworkLoop() {
        guard networkTask == nil else { return }
        networkTask = Task { [weak self] in
            while !Task.isCancelled {
                let began = Date()
                await self?.helloOnce()
                let wait = HelloRound.wait(elapsed: Date().timeIntervalSince(began))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stopNetworkLoop() {
        networkTask?.cancel()
        networkTask = nil
    }

    private func helloOnce() async {
        guard networkConnected, let gw = networkGateway, let bt = networkBT,
              !networkAuthKey.isEmpty else { return }
        let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        let name = bt.deviceName.trimmingCharacters(in: .whitespaces)
        let hello = NetHello(
            id: Self.networkID,
            name: String((name.isEmpty ? "iPhone" : name).prefix(40)),
            platform: platform,
            lan: SuperNetwork.localNetworks(),
            lines: Array(networkLineNames().prefix(8)),
            sharing: bt.shareCellular && !bt.teamKey.isEmpty)
        // A try that doesn't reach the agent is tried again (HelloRound). A
        // whole missed round is harmless here: the list and borrowing keep
        // their last values.
        let key = networkAuthKey
        let devices = await HelloRound.run(
            pause: { _ = try? await Task.sleep(nanoseconds: UInt64(HelloRound.gap * 1_000_000_000)) },
            attempt: { try? await self.fetchNetwork(host: gw, key: key, hello: hello) })
        guard let devices else { return }
        networkApply(devices)
    }

    /// POST the hello to the agent at gateway:8765 through the tunnel and read
    /// the device list back. Plain HTTP inside the encrypted tunnel, on a raw
    /// connection, as the app side does — but routed through the tunnel from
    /// inside the provider, which an ordinary connection here would not be.
    private func fetchNetwork(host: String, key: String, hello: NetHello) async throws -> [NetDevice] {
        let body = try JSONEncoder().encode(hello)
        var head = "POST /v1/network HTTP/1.1\r\n"
        head += "Host: \(host):8765\r\n"
        head += "Authorization: Bearer \(key)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)

        let endpoint = NWHostEndpoint(hostname: host, port: "8765")
        let conn = createTCPConnectionThroughTunnel(to: endpoint, enableTLS: false,
                                                    tlsParameters: nil, delegate: nil)
        let box = NetFetchBox()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[NetDevice], Error>) in
            func finish(_ r: Result<[NetDevice], Error>) {
                box.queue.sync {
                    if box.done { return }
                    box.done = true
                    box.observer?.invalidate()   // remove the KVO before cancel, so cancel's
                    box.observer = nil            // state change isn't re-delivered (and no cycle)
                    conn.cancel()
                    cont.resume(with: r)
                }
            }
            func readMore() {
                conn.readMinimumLength(1, maximumLength: 65536) { data, error in
                    if let data, !data.isEmpty { box.append(data) }
                    if error != nil || (data?.isEmpty ?? true) {
                        if let devices = Self.parseDevices(box.bytes) { finish(.success(devices)) }
                        else { finish(.failure(error ?? NetAgentError(message: "closed early"))) }
                        return
                    }
                    readMore()
                }
            }
            box.observer = NetStateObserver(conn) { state in
                switch state {
                case .connected:
                    conn.write(payload) { err in
                        if let err { finish(.failure(err)) } else { readMore() }
                    }
                case .disconnected, .cancelled:
                    if let devices = Self.parseDevices(box.bytes) { finish(.success(devices)) }
                    else { finish(.failure(NetAgentError(message: "closed"))) }
                default:
                    break
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + HelloRound.tryTimeout) {
                finish(.failure(NetAgentError(message: "timed out")))
            }
        }
    }

    /// "HTTP/1.1 200 …\r\n…\r\n\r\n{\"devices\":[…]}" → the devices.
    private static func parseDevices(_ raw: Data) -> [NetDevice]? {
        guard let sep = raw.range(of: Data("\r\n\r\n".utf8)),
              let headText = String(data: raw[..<sep.lowerBound], encoding: .utf8),
              let statusLine = headText.split(separator: "\r\n").first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, Int(parts[1]) == 200 else { return nil }
        struct NetList: Decodable { let devices: [NetDevice] }
        return (try? JSONDecoder().decode(NetList.self, from: Data(raw[sep.upperBound...])))?.devices
    }
}

/// Mutable state shared across the NWTCPConnection callbacks, guarded by its
/// own serial queue.
private final class NetFetchBox {
    let queue = DispatchQueue(label: "bondtun.net.fetch")
    private var data = Data()
    var done = false
    var observer: NetStateObserver?
    func append(_ d: Data) { queue.sync { data.append(d) } }
    var bytes: Data { queue.sync { data } }
}

/// KVO on NWTCPConnection.state — there is no closure-based state API. A string
/// keypath so it works whether or not the Swift overlay marks `state` dynamic.
private final class NetStateObserver: NSObject {
    private let conn: NWTCPConnection
    private let onState: (NWTCPConnectionState) -> Void
    private var watching = false

    init(_ conn: NWTCPConnection, _ onState: @escaping (NWTCPConnectionState) -> Void) {
        self.conn = conn
        self.onState = onState
        super.init()
        watching = true
        conn.addObserver(self, forKeyPath: "state", options: [.initial, .new], context: nil)
    }

    func invalidate() {
        if watching { conn.removeObserver(self, forKeyPath: "state"); watching = false }
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        onState(conn.state)
    }
}
