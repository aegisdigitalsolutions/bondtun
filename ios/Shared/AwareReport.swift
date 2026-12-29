// Wi-Fi Aware test (More → Switches → Wi-Fi Aware test): what the app and the tunnel tell
// each other about it. Off unless started by hand; nothing else uses it.
import Foundation

/// What a device does on a Wi-Fi Aware link. One device answers and the others
/// connect to it (AwareLinker).
enum AwareRole: String, Codable, CaseIterable, Sendable { case answer, connect }

/// Both ends must ask for the same. Apple: `realtime` puts delay first "at the
/// expense of" other Wi-Fi use at the same time, `bulk` supports it. The first
/// test used realtime: it failed while the iPhones were joined to a Wi-Fi, and
/// linked at once after they left it.
enum AwareMode: String, Codable, CaseIterable, Sendable {
    case alongside   // bulk
    case lowDelay    // realtime
}

/// When a link is given up and made again. iOS can leave one "preparing" or
/// "waiting" for minutes, or for good. Times in ms.
struct AwareWatch: Equatable, Sendable {
    /// The other device may only start answering some seconds after it is found.
    static let answerMs: UInt64 = 30_000
    /// iOS said it couldn't connect and hasn't got further since.
    static let troubleMs: UInt64 = 5_000
    /// Both sides send at least every 2 s.
    static let silentMs: UInt64 = 15_000

    var started: UInt64
    var lastHeard: UInt64?
    var troubleSince: UInt64?

    init(started: UInt64) { self.started = started }

    mutating func heard(at now: UInt64) {
        lastHeard = now
        troubleSince = nil
    }
    mutating func trouble(at now: UInt64) { if troubleSince == nil { troubleSince = now } }
    mutating func troubleOver() { troubleSince = nil }

    /// Why the link should be made again; nil: it's fine, or may still come up.
    func ended(at now: UInt64) -> String? {
        if let t = troubleSince, now >= t + Self.troubleMs { return "couldn't connect" }
        guard let last = lastHeard else {
            return now >= started + Self.answerMs ? "no answer in \(Self.answerMs / 1000) s" : nil
        }
        return now >= last + Self.silentMs ? "nothing heard for \(Self.silentMs / 1000) s" : nil
    }

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }
}

/// How long to wait before the next try: longer each time none came up. iOS
/// leaks a little on every try, and after enough of them Wi-Fi Aware stays
/// broken, "preparing" for ever, until the device is restarted
/// (developer.apple.com/forums/thread/828351).
struct AwareRetry: Equatable, Sendable {
    static let firstSec = 3
    static let longestSec = 60
    private(set) var waitSec = firstSec

    mutating func failed() { waitSec = min(waitSec * 2, Self.longestSec) }
    mutating func worked() { waitSec = Self.firstSec }
}

/// The app → tunnel message.
struct AwareAsk: Codable, Equatable {
    enum Action: String, Codable { case start, stop, read }
    var action: Action
    /// For start.
    var role: AwareRole?
    var mode: AwareMode?

    /// Under its own key, so it never passes for a test or a snapshot request, nor one for it.
    private struct Wire: Codable { let bondtunAware: AwareAsk }

    func encode() -> Data { (try? JSONEncoder().encode(Wire(bondtunAware: self))) ?? Data() }

    static func decode(_ data: Data) -> AwareAsk? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(Wire.self, from: data))?.bondtunAware
    }
}

/// One datagram of the test: a number once a second, sent back by the other
/// device. The S26's side reads and writes the same JSON (AwareTest.kt).
struct AwarePing: Codable, Sendable, Equatable {
    var n: Int
    var reply: Bool

    func encode() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    static func decode(_ data: Data) -> AwarePing? { try? JSONDecoder().decode(AwarePing.self, from: data) }
}

/// One linked device, as this one sees it.
struct AwarePeer: Codable, Equatable {
    var name: String
    var sent = 0
    var answered = 0
    var rttMs: Double?
    /// Longest time without an answer since the first one: with the phone
    /// locked, this is what tells whether the link stayed up.
    var longestSilence: Double = 0
    var firstAnswer: Date?
    var lastAnswer: Date?
    /// How often the link had to be made again.
    var remade = 0
    /// iOS's own signal reading, 0...1.
    var signal: Double?

    mutating func heard(at now: Date, rttMs: Double) {
        if let last = lastAnswer { longestSilence = max(longestSilence, now.timeIntervalSince(last)) }
        if firstAnswer == nil { firstAnswer = now }
        lastAnswer = now
        answered += 1
        self.rttMs = rttMs
    }

    /// The longest silence, counting one still going on.
    func silence(at now: Date) -> Double {
        max(longestSilence, lastAnswer.map { now.timeIntervalSince($0) } ?? 0)
    }

    func line(at now: Date) -> String {
        guard let first = firstAnswer, let last = lastAnswer else { return "\(name): no answer yet (\(sent) sent)" }
        var s = "\(name): \(answered) of \(sent) answered over \(Int(last.timeIntervalSince(first))) s"
        if let rttMs { s += String(format: ", last %.0f ms", rttMs) }
        s += String(format: ", longest silence %.0f s", silence(at: now))
        if remade > 0 { s += ", remade \(remade)x" }
        if let signal { s += String(format: ", signal %.0f%%", signal * 100) }
        return s
    }
}

struct AwareReport: Codable, Equatable {
    /// "App" or "Tunnel": the process it ran in. "Lines": Bondtun's lines over Wi-Fi Aware.
    var place: String
    var role: AwareRole?
    var mode: AwareMode?
    var running = false
    /// nil: not asked yet.
    var supported: Bool?
    /// How many devices iOS lets this one be linked to at once.
    var maxDevices: Int?
    /// The paired devices this process can see.
    var paired: [String] = []
    var peers: [AwarePeer] = []
    /// This device's local networks while it ran (en0: Wi-Fi, bridge100: its hotspot).
    var networks: [String] = []
    var events: [String] = []

    static let maxEvents = 60
    /// The start is kept too: what went wrong first says more than its repeats.
    static let firstEvents = 20

    mutating func note(_ text: String, at now: Date = Date()) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        events.append(f.string(from: now) + " " + text)
        let over = events.count - Self.maxEvents
        if over > 0 { events.removeSubrange(Self.firstEvents..<(Self.firstEvents + over)) }
    }

    func encode() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func decode(_ data: Data) -> AwareReport? { try? JSONDecoder().decode(AwareReport.self, from: data) }

    /// For Copy, and what the screen shows.
    func text(at now: Date = Date()) -> String {
        var out = ["\(place): \(running ? "running" : "stopped")" + (role.map { ", this device \($0 == .answer ? "answers" : "connects")" } ?? "")
            + (mode.map { ", \($0 == .alongside ? "alongside Wi-Fi" : "low delay")" } ?? "")]
        out.append("Wi-Fi Aware: " + (supported.map { $0 ? "supported" : "NOT supported" } ?? "not checked")
                   + (maxDevices.map { ", up to \($0) devices at once" } ?? ""))
        out.append("Paired devices it can see: " + (paired.isEmpty ? "none" : paired.joined(separator: ", ")))
        out.append("Local networks: " + (networks.isEmpty ? "none" : networks.joined(separator: ", ")))
        out += peers.map { $0.line(at: now) }
        return (out + events).joined(separator: "\n")
    }
}
