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
    private var exitName = ""

    /// "17.0.0.0/8" -> route
    static func route(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.trimmingCharacters(in: .whitespaces).split(separator: "/")
        guard parts.count == 2, let bits = Int(parts[1]), bits >= 0, bits <= 32 else { return nil }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << UInt32(32 - bits)
        let m = "\(mask >> 24 & 255).\(mask >> 16 & 255).\(mask >> 8 & 255).\(mask & 255)"
        return NEIPv4Route(destinationAddress: String(parts[0]), subnetMask: m)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let cfg = proto.providerConfiguration
        else {
            completionHandler(failure("Missing configuration — open the app and tap Save & Connect."))
            return
        }
        config = cfg
        let text = cfg["configText"] as? String ?? ""
        var perr: NSError?
        guard let conf = MobileParseConfig(text, cfg["profile"] as? String ?? "", cfg["exit"] as? String ?? "", &perr) else {
            completionHandler(failure("Config: " + (perr?.localizedDescription ?? "could not read it")))
            return
        }
        let server = conf.exitAddr()
        let psk = conf.exitKey()
        if server.isEmpty || psk.isEmpty || psk == "PASTE-KEY-HERE" {
            completionHandler(failure("Config: add your exit under [Exit] as  name = ip:port, key"))
            return
        }
        exitName = conf.exitName()
        let tunIP = cfg["tunIP"] as? String ?? "10.77.0.2"
        let host = server.split(separator: ":").first.map(String.init) ?? server

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: host)
        let v4 = NEIPv4Settings(addresses: [tunIP], subnetMasks: ["255.255.255.0"])
        v4.includedRoutes = [NEIPv4Route.default()]
        var excluded = [
            NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
        ]
        // DIRECT rules, plus Apple's 17.0.0.0/8 under Money (Apple Pay / Wallet /
        // iCloud stay off the datacenter address).
        for cidr in conf.directCIDRs().split(separator: ",") {
            if let r = Self.route(String(cidr)) { excluded.append(r) }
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
            do {
                try t.setConfig(text, profile: conf.profile())
            } catch {
                t.close()
                completionHandler(self.failure("Config: " + error.localizedDescription))
                return
            }
            self.writer = w
            self.tunnel = t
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
            if String(data: messageData, encoding: .utf8) == "json" {
                guard let t = self.tunnel,
                      var obj = (try? JSONSerialization.jsonObject(with: Data(t.statsJSON().utf8))) as? [String: Any]
                else { completionHandler?(nil); return }
                if !self.pathErrors.isEmpty { obj["errors"] = self.pathErrors }
                obj["exit"] = self.exitName
                completionHandler?(try? JSONSerialization.data(withJSONObject: obj))
                return
            }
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
