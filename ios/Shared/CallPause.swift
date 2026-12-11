// No lending during a call ([Lines] pause-on-calls), the same as the S26's
// (CallPause.kt). A borrowed line runs on this phone's own radio, the one a
// call rides on, so while this phone rings or is on a call (a regular call or
// an app call that uses CallKit), the tunnel stops offering its cellular: the
// devices borrowing it are told the line is down at their next hello (every
// 2 s) and move off it. Lending comes back `resumeAfter` seconds after the
// call ends, so call waiting or a quick call-back doesn't flap it.
import Foundation

enum CallPause {
    static let resumeAfter: TimeInterval = 5

    /// `endedAgo`: seconds since the last call ended; nil when none has lately.
    static func paused(setting: Bool, inCall: Bool, endedAgo: TimeInterval?) -> Bool {
        setting && (inCall || (endedAgo.map { $0 < resumeAfter } ?? false))
    }
}
