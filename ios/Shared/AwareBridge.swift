// Lets the line sharing code (relay/bt_relay.c, on ordinary sockets) use one
// Wi-Fi Aware link, which ordinary sockets can't: datagrams go in and out of
// sockets on this device's own 127.0.0.1, and between the two devices as
// frames over the link.
//
//   borrower's socket → borrowPort [this bridge] ⇒ link ⇒ [its bridge] → lender
//
// Several sockets share the link (one per borrowed line, one that asks what is
// shared), and the lender tells its borrowers apart by where they send from.
// So each gets a channel: the first byte of a frame is its number (0...126),
// plus 0x80 on what the lender sends back. 0xFF alone is a sign of life.
// Both directions work on one link, whichever device made it.
import Foundation

final class AwareBridge: @unchecked Sendable {
    static let alive: UInt8 = 0xFF
    private static let back: UInt8 = 0x80
    private static let channels: UInt8 = 127
    /// A channel is given to another socket only after the other device has
    /// closed its side of it.
    private static let lentIdleMs: UInt64 = 60_000
    private static let reuseMs: UInt64 = 120_000

    private struct Channel { var port: UInt16; var used: UInt64 }
    private struct Lent { let fd: Int32; let source: DispatchSourceRead; var used: UInt64 }

    /// The sharing device, as this one's borrowing code reaches it: 127.0.0.1, this port.
    let borrowPort: UInt16
    /// Frames for the link. When the link can't keep up the new ones are
    /// dropped, as a full socket does: the tunnel has little memory.
    let outgoing: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private let queue = DispatchQueue(label: "bondtun.aware.bridge")
    private let borrowFD: Int32
    private let borrowSource: DispatchSourceRead
    // on `queue`
    private var channel: [UInt8: Channel] = [:]
    private var byPort: [UInt16: UInt8] = [:]
    private var lent: [UInt8: Lent] = [:]
    private var lenderPort: UInt16?
    private var closed = false
    private var buffer = [UInt8](repeating: 0, count: 4096)

    init?() {
        guard let (fd, port) = Self.localSocket() else { return nil }
        borrowFD = fd
        borrowPort = port
        (outgoing, out) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(256))
        borrowSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        borrowSource.setEventHandler { [weak self] in self?.readBorrowers() }
        borrowSource.setCancelHandler { Darwin.close(fd) }
        borrowSource.resume()
    }

    deinit {
        // a source is released only after its cancel handler closed the socket
        borrowSource.cancel()
        for l in lent.values { l.source.cancel() }
        out.finish()
    }

    /// Where this device's lender listens on 127.0.0.1; nil: it shares nothing.
    func setLender(port: UInt16?) {
        queue.async {
            guard port != self.lenderPort else { return }
            self.lenderPort = port
            self.dropLent { _ in true }
        }
    }

    /// Called every 2 s: tells the other device the link works, and tidies up.
    func keepAlive() {
        out.yield(Data([Self.alive]))
        queue.async {
            let now = AwareWatch.now()
            self.dropLent { now > $0.used + Self.lentIdleMs }
        }
    }

    /// A frame from the other device.
    func received(_ frame: Data) {
        queue.async {
            guard !self.closed, frame.count > 1, let first = frame.first, first != Self.alive else { return }
            let body = frame.dropFirst()
            if first & Self.back != 0 {
                guard let c = self.channel[first & ~Self.back] else { return }
                Self.send(self.borrowFD, body, to: c.port)
            } else if let l = self.lentSocket(first) {
                _ = body.withUnsafeBytes { Darwin.send(l, $0.baseAddress, $0.count, 0) }
            }
        }
    }

    func close() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.borrowSource.cancel()
            self.dropLent { _ in true }
            self.out.finish()
        }
    }

    // MARK: this device borrows

    private func readBorrowers() {
        for _ in 0..<64 {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(borrowFD, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard n > 0 else { return }
            guard let c = channel(for: UInt16(bigEndian: from.sin_port)) else { continue }
            yield(c, n)
        }
    }

    private func channel(for port: UInt16) -> UInt8? {
        let now = AwareWatch.now()
        if let c = byPort[port] {
            channel[c]?.used = now
            return c
        }
        let free = (0..<Self.channels).first { channel[$0] == nil }
            ?? channel.filter { now > $0.value.used + Self.reuseMs }.min { $0.value.used < $1.value.used }?.key
        guard let c = free else { return nil }
        if let old = channel[c] { byPort[old.port] = nil }
        channel[c] = Channel(port: port, used: now)
        byPort[port] = c
        return c
    }

    // MARK: this device lends

    /// The socket that stands for the other device's channel `c` at the lender here.
    private func lentSocket(_ c: UInt8) -> Int32? {
        let now = AwareWatch.now()
        if let l = lent[c] {
            lent[c]?.used = now
            return l.fd
        }
        guard let lenderPort, let (fd, _) = Self.localSocket() else { return nil }
        var to = Self.local(lenderPort)
        let ok = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else {
            Darwin.close(fd)
            return nil
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            for _ in 0..<64 {
                let n = recv(fd, &self.buffer, self.buffer.count, 0)
                guard n > 0 else { return }
                self.yield(c | Self.back, n)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        lent[c] = Lent(fd: fd, source: source, used: now)
        return fd
    }

    private func dropLent(where drop: (Lent) -> Bool) {
        for (c, l) in lent where drop(l) {
            l.source.cancel()   // closes the socket
            lent[c] = nil
        }
    }

    // MARK: helpers

    private func yield(_ first: UInt8, _ n: Int) {
        var frame = Data(capacity: n + 1)
        frame.append(first)
        frame.append(contentsOf: buffer[0..<n])
        out.yield(frame)
    }

    private static func send(_ fd: Int32, _ body: Data, to port: UInt16) {
        var to = local(port)
        _ = body.withUnsafeBytes { bytes in
            withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func local(_ port: UInt16) -> sockaddr_in {
        var s = sockaddr_in()
        s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        s.sin_family = sa_family_t(AF_INET)
        s.sin_port = port.bigEndian
        s.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return s
    }

    /// A non-blocking UDP socket on 127.0.0.1, and the port it got.
    static func localSocket() -> (fd: Int32, port: UInt16)? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var a = local(0)
        let bound = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, let port = port(of: fd) else {
            Darwin.close(fd)
            return nil
        }
        return (fd, port)
    }

    static func port(of fd: Int32) -> UInt16? {
        var a = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return rc == 0 ? UInt16(bigEndian: a.sin_port) : nil
    }
}
