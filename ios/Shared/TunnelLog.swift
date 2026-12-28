// Bondtun: why the tunnel went down and when, kept by the tunnel itself so
// it covers the time the app is closed. The app shows it (More → Drops and
// reconnects). Pure Foundation: the profile tests run it.
import Foundation

struct TunnelEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case started, connected, serverLost, wentDirect, serverBack, toBackup, toMain, failed, stopped, killed, phoneRestarted
    }
    /// Seconds since 1970.
    var at: Double
    var kind: Kind
    var detail: String = ""

    var title: String {
        switch kind {
        case .started: return "Started"
        case .connected: return "Connected"
        case .serverLost: return "Lost the server"
        case .wentDirect: return "Went direct (no tunnel) until the server is back"
        case .serverBack: return "Server is back"
        case .toBackup: return "Switched to the backup server"
        case .toMain: return "Back on the main server"
        case .failed: return "Couldn't connect"
        case .stopped: return "Turned off"
        case .killed: return "iOS ended the tunnel"
        case .phoneRestarted: return "This device restarted"
        }
    }

    /// Something went wrong here (as against a start or a normal stop).
    var isTrouble: Bool {
        switch kind {
        case .serverLost, .wentDirect, .toBackup, .failed, .killed: return true
        case .started, .connected, .serverBack, .toMain, .stopped, .phoneRestarted: return false
        }
    }
}

struct TunnelLog: Codable, Equatable {
    static let maxEvents = 40

    /// The tunnel's last sign of life. Still there at the next start: the
    /// tunnel never got to stop, so iOS ended it or the device restarted.
    struct Life: Codable, Equatable {
        var at: Double
        /// When the device was started (kern.boottime), seconds since 1970.
        var boot: Double
        var memoryMB: Double?
    }

    private(set) var events: [TunnelEvent] = []
    private(set) var life: Life?

    mutating func add(_ kind: TunnelEvent.Kind, _ detail: String = "", at: Double) {
        events.append(TunnelEvent(at: at, kind: kind, detail: detail))
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
    }

    mutating func start(byYou: Bool, at: Double, boot: Double) {
        if let life {
            // the boot time moves a little when the clock is corrected
            if abs(life.boot - boot) > 60 {
                add(.phoneRestarted, at: boot)
            } else {
                let mb = life.memoryMB.map { String(format: " It was using %.0f MB.", $0) } ?? ""
                add(.killed, "No warning: usually its memory limit, or a crash." + mb, at: life.at)
            }
        }
        add(.started, byYou ? "By you" : "By iOS (stay connected, or the switch in Settings)", at: at)
        life = Life(at: at, boot: boot, memoryMB: nil)
    }

    mutating func alive(at: Double, memoryMB: Double?) {
        guard life != nil else { return }
        life?.at = at
        life?.memoryMB = memoryMB
    }

    /// The tunnel is ending in an orderly way.
    mutating func end(_ kind: TunnelEvent.Kind, _ detail: String, at: Double) {
        add(kind, detail, at: at)
        life = nil
    }
}

/// Start options the app and the widget pass, so the tunnel can tell their
/// starts from iOS's own (Connect On Demand, the switch in Settings).
enum TunnelStart {
    static let byYou = "bondtun.byYou"
    static let options: [String: NSObject] = [byYou: NSNumber(value: true)]
}
