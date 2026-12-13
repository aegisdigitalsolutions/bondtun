// Bondtun: the engine settings a profile can set beyond the original
// sections (Profile [General] and [Engine] keys). Every optional left nil
// keeps the engine's own default, so an older app's configuration behaves as
// before.
import Foundation

struct EngineTuning: Equatable, ProviderConfigSection {
    /// Use the IPv6 address the server assigns (off: IPv6 stays blocked inside the tunnel).
    var ipv6 = false
    var reconnectInterval = 5
    /// mqvpn_log_level_t (0 debug ... 3 error).
    var logLevel: Int?
    /// mqvpn_cc_t (0 bbr2, 1 bbr, 2 cubic, 3 none); nil = bbr while copying to every line, else bbr2.
    var congestion: Int?
    /// Ask the server to use the same scheduler for downloads.
    var serverScheduler = true
    var bbr2FastConvergence: Bool?
    var bbr2RttvarCompensation: Bool?
    var reorderMaxWaitMs: Int?
    var tcpLaneMaxFlows = 64
    var tcpLaneIdleSec = 300
    /// mqvpn_reinjection_t (0 off, 1 deadline, 2 idle).
    var reinjection: Int?
    /// Download cap in bytes per second; 0 = none; nil = 1 Gbit/s while the TCP lane is on.
    var downloadLimitBytesPerSec: UInt64?
    var multipath = true
    var tunMTU: Int?
    /// Packets in the shared upload queue (engine-patches.sh); nil = built-in.
    var uploadQueuePackets: Int?
    /// Bytes in the per-connection upload queue; nil = built-in.
    var fairQueueBytes: Int?
    /// Faxe Tun's tunnel size while the TCP lane is on (engine-patches.sh); nil = Bond Tun.
    var faxeMTU: Int?
    /// The most the iPhone's tunnel interface takes: NetworkExtension clips a
    /// bigger MTU to 1500 (4096-byte buffers less headroom).
    static let iPhoneFaxeMTU = 4064
    /// Most memory (MB) for upload packets the tunnel holds (engine-patches.sh
    /// hold limit): waiting, or sent and not yet confirmed. nil = iPhoneHoldLimitMB.
    var holdLimitMB: Int?
    /// The tunnel's memory (MB) at which reading waits while memory climbs
    /// (MemoryGuard); 0 = off; nil = iPhoneMemoryGuardMB.
    var memoryGuardMB: Int?
    /// Seconds of silence before the connection counts as dead (engine-patches.sh 11),
    /// 20 to 120; nil = the engine's own 120.
    var deadAfterSec: Int?
    /// iOS ends a packet tunnel past 50 MB; the engine's own hold is about 35.
    static let iPhoneHoldLimitMB = 16
    static let iPhoneMemoryGuardMB = 44
    /// Room the guard leaves under the limit iOS actually gives the tunnel.
    static let guardHeadroomMB = 6
    /// The guard when the profile sets none: 6 MB under the limit the tunnel
    /// measured at start (iOS's, which an increased-memory-limit entitlement
    /// on the tunnel would raise), or iPhoneMemoryGuardMB when unmeasured.
    static func defaultMemoryGuardMB(limitMB: Double?) -> Int {
        guard let limitMB, limitMB >= 24 else { return iPhoneMemoryGuardMB }
        return Int(limitMB.rounded(.down)) - guardHeadroomMB
    }
    /// One held packet: xquic's packet record (608 bytes) and its 1.4 KB
    /// buffer, as malloc rounds them up.
    static let bytesPerHeldPacket = 2200
    static func heldPackets(megabytes: Int) -> Int { megabytes * 1_048_576 / bytesPerHeldPacket }
    /// Upload cap in bits a second, every line together (engine-patches.sh section 6); nil = none.
    var uploadLimitBps: UInt64?
    /// Upload at this percent of what the server confirmed lately; nil = off.
    var followPercent: Int?
    var followWindowMs = 1000
    var followStartBps: UInt64 = 10_000_000
    /// What goes out at once before the limits pace it.
    var uploadBurstBytes = 64 * 1024
    /// BBR2 / BBR numbers from the profile ("bbr2.loss-threshold" = 10); unset ones keep the protocol's.
    var ccValues: [String: Double] = [:]

    private enum Key {
        static let ipv6 = "tune.ipv6", reconnect = "tune.reconnectInterval", log = "tune.logLevel"
        static let cc = "tune.congestion", serverSched = "tune.serverScheduler"
        static let bbr2Fast = "tune.bbr2FastConvergence", bbr2Rttvar = "tune.bbr2RttvarCompensation"
        static let reorderWait = "tune.reorderMaxWaitMs"
        static let laneFlows = "tune.tcpLaneMaxFlows", laneIdle = "tune.tcpLaneIdleSec"
        static let reinjection = "tune.reinjection", download = "tune.downloadLimit"
        static let multipath = "tune.multipath", tunMTU = "tune.tunMTU"
        static let uploadQueue = "tune.uploadQueue", fairQueue = "tune.fairQueueBytes"
        static let faxeMTU = "tune.faxeMTU"
        static let holdLimit = "tune.holdLimitMB", memoryGuard = "tune.memoryGuardMB"
        static let deadAfter = "tune.deadAfterSec"
        static let uploadLimit = "tune.uploadLimitBps", followPercent = "tune.followPercent"
        static let followWindow = "tune.followWindowMs", followStart = "tune.followStartBps"
        static let uploadBurst = "tune.uploadBurstBytes"
        static let ccNumbers = "tune.ccNumbers"
    }

    init() {}

    init(providerConfiguration d: [String: Any]?) {
        func int(_ k: String, _ range: ClosedRange<Int>) -> Int? {
            guard let n = d?[k] as? NSNumber, let v = ReorderSettings.exactInt(n), range.contains(v) else { return nil }
            return v
        }
        func bool(_ k: String) -> Bool? {
            guard let n = d?[k] as? NSNumber, ReorderSettings.isBool(n) else { return nil }
            return n.boolValue
        }
        ipv6 = bool(Key.ipv6) ?? false
        reconnectInterval = int(Key.reconnect, 1...300) ?? 5
        logLevel = int(Key.log, 0...3)
        congestion = int(Key.cc, 0...3)
        serverScheduler = bool(Key.serverSched) ?? true
        bbr2FastConvergence = bool(Key.bbr2Fast)
        bbr2RttvarCompensation = bool(Key.bbr2Rttvar)
        reorderMaxWaitMs = int(Key.reorderWait, 1...2000)
        tcpLaneMaxFlows = int(Key.laneFlows, 1...64) ?? 64
        tcpLaneIdleSec = int(Key.laneIdle, 10...3600) ?? 300
        reinjection = int(Key.reinjection, 0...2)
        if let n = d?[Key.download] as? NSNumber, !ReorderSettings.isBool(n), n.int64Value >= 0 {
            downloadLimitBytesPerSec = min(n.uint64Value, 10_000_000_000)
        }
        multipath = bool(Key.multipath) ?? true
        tunMTU = int(Key.tunMTU, 0...9000)
        uploadQueuePackets = int(Key.uploadQueue, 8...1024)
        fairQueueBytes = int(Key.fairQueue, 16 * 1024...4 * 1024 * 1024)
        faxeMTU = int(Key.faxeMTU, 1280...9000)
        holdLimitMB = int(Key.holdLimit, 2...64)
        deadAfterSec = int(Key.deadAfter, 20...120)
        memoryGuardMB = int(Key.memoryGuard, 0...48).flatMap { $0 == 0 || $0 >= 16 ? $0 : nil }
        if let n = d?[Key.uploadLimit] as? NSNumber, !ReorderSettings.isBool(n), n.int64Value > 0 {
            uploadLimitBps = min(n.uint64Value, 80_000_000_000)
        }
        followPercent = int(Key.followPercent, 1...1000)
        followWindowMs = int(Key.followWindow, 100...10000) ?? 1000
        if let n = d?[Key.followStart] as? NSNumber, !ReorderSettings.isBool(n), n.int64Value > 0 {
            followStartBps = min(n.uint64Value, 10_000_000_000)
        }
        uploadBurstBytes = int(Key.uploadBurst, 2048...(64 << 20)) ?? 64 * 1024
        if let cc = d?[Key.ccNumbers] as? [String: NSNumber] {
            for (k, n) in cc where (k.hasPrefix("bbr2.") || k.hasPrefix("bbr.")) && !ReorderSettings.isBool(n) {
                let v = n.doubleValue
                if v.isFinite { ccValues[k] = v }
            }
        }
    }

    func merged(into d: inout [String: Any]) {
        d[Key.ipv6] = NSNumber(value: ipv6)
        d[Key.reconnect] = NSNumber(value: reconnectInterval)
        d[Key.serverSched] = NSNumber(value: serverScheduler)
        d[Key.laneFlows] = NSNumber(value: tcpLaneMaxFlows)
        d[Key.laneIdle] = NSNumber(value: tcpLaneIdleSec)
        d[Key.multipath] = NSNumber(value: multipath)
        if let logLevel { d[Key.log] = NSNumber(value: logLevel) }
        if let congestion { d[Key.cc] = NSNumber(value: congestion) }
        if let bbr2FastConvergence { d[Key.bbr2Fast] = NSNumber(value: bbr2FastConvergence) }
        if let bbr2RttvarCompensation { d[Key.bbr2Rttvar] = NSNumber(value: bbr2RttvarCompensation) }
        if let reorderMaxWaitMs { d[Key.reorderWait] = NSNumber(value: reorderMaxWaitMs) }
        if let reinjection { d[Key.reinjection] = NSNumber(value: reinjection) }
        if let downloadLimitBytesPerSec { d[Key.download] = NSNumber(value: downloadLimitBytesPerSec) }
        if let tunMTU { d[Key.tunMTU] = NSNumber(value: tunMTU) }
        if let uploadQueuePackets { d[Key.uploadQueue] = NSNumber(value: uploadQueuePackets) }
        if let fairQueueBytes { d[Key.fairQueue] = NSNumber(value: fairQueueBytes) }
        if let faxeMTU { d[Key.faxeMTU] = NSNumber(value: faxeMTU) }
        if let holdLimitMB { d[Key.holdLimit] = NSNumber(value: holdLimitMB) }
        if let deadAfterSec { d[Key.deadAfter] = NSNumber(value: deadAfterSec) }
        if let memoryGuardMB { d[Key.memoryGuard] = NSNumber(value: memoryGuardMB) }
        if let uploadLimitBps { d[Key.uploadLimit] = NSNumber(value: uploadLimitBps) }
        if let followPercent { d[Key.followPercent] = NSNumber(value: followPercent) }
        d[Key.followWindow] = NSNumber(value: followWindowMs)
        d[Key.followStart] = NSNumber(value: followStartBps)
        d[Key.uploadBurst] = NSNumber(value: uploadBurstBytes)
        if !ccValues.isEmpty { d[Key.ccNumbers] = ccValues.mapValues { NSNumber(value: $0) } }
    }
}
