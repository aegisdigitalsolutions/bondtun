// What became of one [BBR2] / [BBR] number (engine-patches.sh 13): whether
// this phone took it, and whether the server runs this phone's downloads on
// it ("ask the server to match"). Shown under the number in Profile.
import Foundation

enum CcStatus {
    enum Tone { case ok, warn, bad }

    /// The engine names behind a profile key: pacing-gains is 8 numbers.
    static func names(keyID: String) -> [String] {
        guard keyID.hasSuffix(".pacing-gains") else { return [keyID] }
        let algo = keyID.dropLast(".pacing-gains".count)
        return (1...8).map { "\(algo).pacing-gain-\($0)" }
    }

    /// "used=N;refused=a.k:why,..." -> [a.k: why]
    static func refused(_ answer: String) -> [String: String] {
        guard let r = answer.range(of: "refused=") else { return [:] }
        var out: [String: String] = [:]
        for item in answer[r.upperBound...].split(separator: ",") {
            let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
            if let k = parts.first, !k.isEmpty { out[k] = parts.count > 1 ? parts[1] : "refused" }
        }
        return out
    }

    /// "a.k=v;..." -> the names sent
    static func sent(_ text: String) -> Set<String> {
        Set(text.split(separator: ";").compactMap { $0.split(separator: "=").first.map(String.init) })
    }

    /// One line for the key, or nil when there is nothing to say (not set, or
    /// not connected). askServer: the profile's server-scheduler switch.
    static func line(keyID: String, info: TunnelInfoSnapshot?, askServer: Bool) -> (text: String, tone: Tone)? {
        guard let info else { return nil }
        let ns = names(keyID: keyID)
        if let here = info.ccRefusedHere, ns.contains(where: here.contains) {
            return ("Not possible on this phone (below the lowest it can run, or too big): using the protocol's own", .bad)
        }
        guard askServer else {
            return ("This phone's uploads use it. Downloads use the server's own (ask the server to match is off)", .ok)
        }
        guard let sentText = info.ccSent, ns.contains(where: sent(sentText).contains) else { return nil }
        guard let answer = info.ccServer, !answer.isEmpty else {
            return ("This phone uses it. The server didn't answer for downloads (update the server): it uses its own", .warn)
        }
        let r = refused(answer)
        if let why = ns.lazy.compactMap({ r[$0] ?? r["all"] }).first {
            let reason = why == "unknown" ? "it doesn't know this number (update the server)"
                : why == "not-allowed" ? "it doesn't take phones' numbers"
                : "not possible there"
            return ("Server refused it (\(reason)): downloads use the server's own", .bad)
        }
        return ("In use: this phone's uploads, and the server for this phone's downloads", .ok)
    }
}
