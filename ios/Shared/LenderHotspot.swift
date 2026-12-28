import Foundation

/// The iPhone (or iPad) on the S26's hotspot. Its Wi-Fi line would send the
/// tunnel straight through Android tethering, which the carrier counts as
/// hotspot data. The borrowed line goes to the S26's lender (UDP 4600), and
/// the S26 app sends it out of its own socket, which counts as phone data.
/// Both ride the same S26 cellular, so the plain Wi-Fi line adds no speed,
/// only hotspot data. While the borrowed line from the Wi-Fi's own router
/// answers, the Wi-Fi gets no line of its own. Once it stops answering, the
/// Wi-Fi line comes back, so the tunnel still connects on any network.
enum LenderHotspot {
    /// A borrowed line that answered this recently counts as working.
    static let answerMs: UInt64 = 5000

    struct Borrowed: Equatable {
        var address: UInt32   // the lender's local address, host order
        var cellular: Bool    // the lender's cellular uplink (not its Wi-Fi)
        var ackedMs: UInt64   // monotonic ms of its last "line up" answer, 0 = never
    }

    /// True while the Wi-Fi line should stay off: the Wi-Fi's router is a
    /// device lending us its cellular, and that line answered in the last 5 s.
    static func holdsWifi(gateway: UInt32?, borrowed: [Borrowed], now: UInt64) -> Bool {
        guard let gateway, gateway != 0 else { return false }
        return borrowed.contains {
            $0.address == gateway && $0.cellular && $0.ackedMs > 0 && now <= $0.ackedMs + answerMs
        }
    }

    /// The same for Bluetooth internet (PathBinder's Bluetooth line): it ends at
    /// the cellular of the device on the other end. True while a borrowed line
    /// from that device answers, over whichever link: then both would be one SIM.
    /// `there`: the borrowed-line names of the devices that answer on that
    /// Bluetooth link; `borrowed`: name and last answer of each borrowed line.
    static func holdsBluetooth(there: Set<String>, borrowed: [(label: String, ackedMs: UInt64)], now: UInt64) -> Bool {
        borrowed.contains { there.contains($0.label) && $0.ackedMs > 0 && now <= $0.ackedMs + answerMs }
    }

    /// "172.20.10.1" -> host-order address; nil for anything else.
    static func ipv4(_ s: String) -> UInt32? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 4 else { return nil }
        var out: UInt32 = 0
        for part in p {
            guard let b = UInt8(part) else { return nil }
            out = out << 8 | UInt32(b)
        }
        return out
    }
}
