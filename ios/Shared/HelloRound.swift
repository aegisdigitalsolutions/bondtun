// One hello round of the super network (TunnelNetwork.swift), the same as the
// S26's (HelloRound.kt). The hello is one small TCP connection through the
// tunnel; a burst of loss on the lines can cost it, and three missed rounds
// (the server's 45 s, ONLINE_S in tools/bondtun-agent.py) take this device off
// your network. A try that doesn't reach the agent is tried again a moment
// later, up to `tries` times; an answer from the agent ends the round. Rounds
// start every `every` seconds, counted from the start of the last one.
import Foundation

enum HelloRound {
    static let every: TimeInterval = 15
    static let tries = 3
    static let gap: TimeInterval = 2
    /// How long one try may take: connect, send, and the answer.
    static let tryTimeout: TimeInterval = 5

    /// Runs `attempt` until it gives an answer or `tries` are used, with
    /// `pause` between tries.
    static func run<T>(tries: Int = HelloRound.tries, pause: () async -> Void,
                       attempt: () async -> T?) async -> T? {
        var used = 0
        while used < tries {
            if used > 0 { await pause() }
            used += 1
            if let answer = await attempt() { return answer }
        }
        return nil
    }

    /// Seconds to wait before the next round, after one that took `elapsed`.
    static func wait(elapsed: TimeInterval) -> TimeInterval { max(0, every - elapsed) }
}
