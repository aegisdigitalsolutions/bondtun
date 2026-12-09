// Talks to bondtun-agent on your server (tools/bondtun-agent.py) to sign in
// to a VPN provider for country locations. The agent only answers through the
// tunnel and only to the server key, so this is plain HTTP inside the
// encrypted tunnel, on a raw TCP connection (no App Transport Security rules
// apply to it).
import Foundation
import Network

struct ServerAgent {
    struct Location: Decodable, Equatable {
        let name: String
        let flag: String
        let port: Int
        let running: Bool?
    }

    struct Provider: Decodable, Equatable {
        let name: String
        let maxActive: Int?
    }

    struct Status: Decodable {
        let provider: Provider?
        let locations: [Location]
    }

    struct AgentError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Failure: Decodable { let error: String }
    private struct Done: Decodable { let ok: Bool }

    /// The agent's address inside the tunnel, e.g. 10.8.0.1.
    let host: String
    let key: String
    var port: UInt16 = 8765

    /// The server's own tunnel address: the first one of the phone's tunnel
    /// subnet (Bondtun's subnets are /24s).
    static func gateway(forAssigned ip: String) -> String? {
        let p = ip.split(separator: ".")
        guard p.count == 4, p.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return "\(p[0]).\(p[1]).\(p[2]).1"
    }

    func status() async throws -> Status {
        try decode(try await send("GET", "/v1/status", body: nil, timeout: 15))
    }

    /// Sends the provider's files and login; the server sets the countries up.
    func signIn(name: String, username: String, password: String,
                files: [(name: String, data: Data)], maxActive: Int) async throws -> Status {
        let body: [String: Any] = [
            "name": name, "username": username, "password": password, "maxActive": maxActive,
            "files": files.map { ["name": $0.name, "data": $0.data.base64EncodedString()] },
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        // first sign-in installs OpenVPN on the server: give it time
        return try decode(try await send("POST", "/v1/provider", body: data, timeout: 600))
    }

    func signOut() async throws {
        let _: Done = try decode(try await send("DELETE", "/v1/provider", body: nil, timeout: 120))
    }

    private struct NetList: Decodable { let devices: [NetDevice] }

    /// The super network: says this device's hello, gets every device back.
    func network(_ hello: NetHello) async throws -> [NetDevice] {
        let data = try JSONEncoder().encode(hello)
        let list: NetList = try decode(try await send("POST", "/v1/network", body: data, timeout: 10))
        return list.devices
    }

    private func decode<T: Decodable>(_ r: (code: Int, body: Data)) throws -> T {
        if r.code == 200, let v = try? JSONDecoder().decode(T.self, from: r.body) { return v }
        if let f = try? JSONDecoder().decode(Failure.self, from: r.body) { throw AgentError(message: f.error) }
        throw AgentError(message: "Your server answered with error \(r.code).")
    }

    private final class Exchange {
        var done = false
        var received = Data()
    }

    private func send(_ method: String, _ path: String, body: Data?, timeout: TimeInterval) async throws -> (code: Int, body: Data) {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw AgentError(message: "Bad port.") }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(key)\r\nConnection: close\r\n"
        if let body { head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        if let body { payload.append(body) }
        let queue = DispatchQueue(label: "bondtun.agent")
        let x = Exchange()
        let unreachable = AgentError(message: "Couldn't reach Bondtun's agent on your server. Connect first, and run the server update (tools/exit-server.sh) once.")

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(code: Int, body: Data), Error>) in
            func finish(_ result: Result<(code: Int, body: Data), Error>) {
                guard !x.done else { return }
                x.done = true
                conn.cancel()
                cont.resume(with: result)
            }
            func receive() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    if let data { x.received.append(data) }
                    if complete || error != nil {
                        if let r = Self.parse(x.received) {
                            finish(.success(r))
                        } else {
                            finish(.failure(error ?? AgentError(message: "Your server's answer was cut off.")))
                        }
                        return
                    }
                    receive()
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { error in
                        if error != nil { finish(.failure(unreachable)) } else { receive() }
                    })
                case .waiting, .failed:
                    finish(.failure(unreachable))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(AgentError(message: "Your server didn't answer in time.")))
            }
        }
    }

    /// "HTTP/1.1 200 OK\r\n…\r\n\r\nbody" → (200, body).
    private static func parse(_ raw: Data) -> (code: Int, body: Data)? {
        guard let split = raw.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: raw[..<split.lowerBound], encoding: .utf8) else { return nil }
        let status = head.split(separator: "\r\n").first?.split(separator: " ")
        guard let s = status, s.count >= 2, let code = Int(s[1]) else { return nil }
        return (code, Data(raw[split.upperBound...]))
    }
}
