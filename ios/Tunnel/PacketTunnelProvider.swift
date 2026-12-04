import Bondcore
import Foundation
import NetworkExtension

/// Receives packets from the Go bond and writes them into the tunnel interface.
final class PacketWriter: NSObject, MobilePacketWriterProtocol {
    weak var flow: NEPacketTunnelFlow?

    init(flow: NEPacketTunnelFlow) {
        self.flow = flow
    }

    func writePacket(_ p: Data?) {
        guard let p = p, let flow = flow else { return }
        flow.writePackets([p], withProtocols: [NSNumber(value: AF_INET)])
    }
}

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var tunnel: MobileTunnel?
    private var writer: PacketWriter?
    private var timer: DispatchSourceTimer?
    private var config: [String: Any] = [:]
    private let pathQueue = DispatchQueue(label: "bondtun.paths")
    private var pathErrors: [String: String] = [:]

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let cfg = proto.providerConfiguration
        else {
            completionHandler(failure("Missing configuration — open the app and tap Save & Connect."))
            return
        }
        config = cfg
        let server = (cfg["server"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let psk = (cfg["psk"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let tunIP = cfg["tunIP"] as? String ?? "10.77.0.2"
        let host = server.split(separator: ":").first.map(String.init) ?? server

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: host)
        let v4 = NEIPv4Settings(addresses: [tunIP], subnetMasks: ["255.255.255.0"])
        v4.includedRoutes = [NEIPv4Route.default()]
        var excluded = [
            NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
        ]
        if cfg["excludeApple"] as? Bool ?? false {
            // Money profile: Apple Pay / Wallet / iCloud live in Apple's own 17.0.0.0/8.
            // Sending them around the tunnel keeps them off the datacenter address.
            excluded.append(NEIPv4Route(destinationAddress: "17.0.0.0", subnetMask: "255.0.0.0"))
        }
        v4.excludedRoutes = excluded
        settings.ipv4Settings = v4
        // Capture IPv6 and drop it, so nothing leaks around the tunnel; apps fall back to IPv4.
        let v6 = NEIPv6Settings(addresses: ["fd77::2"], networkPrefixLengths: [64])
        v6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = v6
        let dns = NEDNSSettings(servers: ["1.1.1.1", "1.0.0.1"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        settings.mtu = 1350

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                completionHandler(error)
                return
            }
            let w = PacketWriter(flow: self.packetFlow)
            var err: NSError?
            guard let t = MobileNewTunnel(psk, server, w, &err) else {
                completionHandler(err ?? self.failure("Could not start the bond."))
                return
            }
            self.writer = w
            self.tunnel = t
            t.setMode(self.config["mode"] as? Int ?? 4)
            t.setPathBackup("cell", backup: (self.config["cellRole"] as? String) == "backup")
            self.pathQueue.async { self.ensurePaths() }
            self.startTimer()
            self.readLoop()
            completionHandler(nil)
        }
    }

    private func readLoop() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self, let t = self.tunnel else { return }
            for (i, p) in packets.enumerated() where protocols[i].int32Value == AF_INET {
                t.send(p)
            }
            self.readLoop()
        }
    }

    /// Attach any path that isn't up yet: S26 hotspot (via its proxy) and own cellular.
    private func ensurePaths() {
        guard let t = tunnel else { return }
        let names = Set(t.pathNames().split(separator: ",").map(String.init))
        let s26 = (config["s26"] as? String ?? "auto").trimmingCharacters(in: .whitespaces)
        let cellRole = config["cellRole"] as? String ?? ((config["useCell"] as? Bool ?? true) ? "bond" : "off")
        let useCell = cellRole != "off"

        if s26.lowercased() == "off" {
            if !names.contains("wifi") {
                attach("wifi") { try t.addPath("wifi", iface: "en0") }
            }
        } else {
            let host = s26.lowercased() == "auto" || s26.isEmpty ? MobileDefaultGateway("en0") : s26
            let link = config["s26Link"] as? String ?? "proxy"
            if host.isEmpty {
                pathErrors["s26"] = "S26 hotspot not found on Wi-Fi (type its IP instead of auto)"
            } else if link == "relay" {
                // Bondtun relay app on the S26: its cellular line and its Wi-Fi uplink (AT&T box)
                if !names.contains("s26-tmo") {
                    attach("s26-tmo") { try t.addRelayPath("s26-tmo", relayAddr: "\(host):4600", uplink: 0, iface: "en0") }
                }
                if !names.contains("s26-wifi") {
                    attach("s26-wifi") { try t.addRelayPath("s26-wifi", relayAddr: "\(host):4600", uplink: 1, iface: "en0") }
                }
            } else if !names.contains("s26") {
                attach("s26") { try t.addSocksPath("s26", socksAddr: "\(host):2080", iface: "en0") }
                if pathErrors["s26"] != nil { pathErrors["s26"]! += " [\(host):2080]" }
            }
        }
        if useCell && !names.contains("cell") {
            attach("cell") { try t.addPath("cell", iface: "pdp_ip0") }
        }
    }

    private func attach(_ name: String, _ f: () throws -> Void) {
        do {
            try f()
            pathErrors[name] = nil
        } catch {
            pathErrors[name] = error.localizedDescription
        }
    }

    private func startTimer() {
        let tm = DispatchSource.makeTimerSource(queue: pathQueue)
        tm.schedule(deadline: .now() + 5, repeating: 5)
        tm.setEventHandler { [weak self] in self?.ensurePaths() }
        tm.resume()
        timer = tm
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        timer?.cancel()
        timer = nil
        tunnel?.close()
        tunnel = nil
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        pathQueue.async { [weak self] in
            guard let self = self else { completionHandler?(nil); return }
            var text = self.tunnel?.stats() ?? "not connected"
            if text.isEmpty { text = "no paths attached yet\n" }
            for (k, v) in self.pathErrors.sorted(by: { $0.key < $1.key }) {
                text += "\(k) error: \(v)\n"
            }
            completionHandler?(text.data(using: .utf8))
        }
    }

    private func failure(_ msg: String) -> NSError {
        NSError(domain: "Bondtun", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
