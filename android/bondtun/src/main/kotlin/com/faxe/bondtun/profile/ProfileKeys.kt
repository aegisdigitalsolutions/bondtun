// Every setting a Bondtun profile can hold, in one table: the same keys, notes
// and defaults as the iPhone (ios/App/ProfileKeys.swift), so one profile file
// works on both. Keys only one phone can use are marked; this phone keeps the
// iPhone-only ones in the file and leaves them alone. Plain Kotlin (no Android
// classes), so the tests run on any JVM.
package com.faxe.bondtun.profile

/** Which phones use a key. */
enum class Platform { BOTH, IPHONE, ANDROID }

sealed class Kind {
    object Bool : Kind()

    /**
     * A whole number. [range] (and 0 when [zero], meaning automatic) is the usual range, shown
     * as a hint: any number is taken. [limit]: what the engine itself takes (the MTUs: 1280-9000);
     * outside it the value is still saved, and the note says the engine keeps its default.
     */
    data class Num(val range: IntRange, val zero: Boolean, val limit: IntRange? = null) : Kind()

    data class Choice(val options: List<String>) : Kind()

    /** Comma-separated IP addresses. */
    object Ips : Kind()

    /** Comma-separated ports, 1-65535. */
    object Ports : Kind()

    /** Comma-separated names (Wi-Fi network names, app package names). */
    object Names : Kind()

    /** off, all-udp, or comma-separated ports. */
    object CopyPorts : Kind()

    /** Any text. */
    object Text : Kind()

    /** A website name (www.example.com), not an IP address. */
    object Host : Kind()

    /** A number with decimals; [range] is the usual one, shown as a hint. */
    data class Dec(val range: ClosedFloatingPointRange<Double>) : Kind()

    /** [count] comma-separated numbers with decimals ([range]: the usual one). */
    data class Decs(val count: Int, val range: ClosedFloatingPointRange<Double>) : Kind()
}

data class ProfileKey(
    val section: String,
    val name: String,
    val kind: Kind,
    /** What applies when the profile leaves the key out; null: the engine decides. */
    private val sharedDefault: String?,
    private val sharedNote: String,
    val advanced: Boolean = false,
    val platform: Platform = Platform.BOTH,
    /** This phone's default, where it differs from the iPhone's. */
    private val androidDefault: String? = null,
    /** This phone's note, where the iPhone's would be wrong here. */
    private val androidNote: String? = null,
    /** The protocol's own value, for keys with no default (BBR2 / BBR): shown, never set. */
    val protocolValue: String? = null,
) {
    val id: String get() = "${section.lowercase()}.$name"

    /** The default on this phone. */
    val defaultValue: String? get() = androidDefault ?: sharedDefault

    val note: String get() = androidNote ?: sharedNote

    /** Used on this phone (the others stay in the file untouched). */
    val onThisPhone: Boolean get() = platform != Platform.IPHONE

    /** null when [raw] is acceptable, otherwise what is wrong. */
    fun problem(raw: String): String? {
        val v = raw.trim()
        return when (val k = kind) {
            Kind.Bool -> if (bool(v) == null) "$name takes true or false" else null
            // any whole number: the usual range is only a hint (unusual())
            is Kind.Num -> if (v.toIntOrNull() == null) "$name takes a whole number" else null
            is Kind.Choice ->
                if (v.lowercase() in k.options) null else "$name takes one of: ${k.options.joinToString(", ")}"
            Kind.Ips -> split(v).firstOrNull { !isIP(it) }?.let { "$name: $it is not an IP address" }
            Kind.Ports -> split(v).firstOrNull { p -> p.toIntOrNull()?.let { it in 1..65535 } != true }
                ?.let { "$name: $it is not a port" }
            Kind.CopyPorts -> {
                val low = v.lowercase()
                if (low == "off" || low == "all-udp" || low.isEmpty()) return null
                val items = split(v)
                val bad = items.firstOrNull { p -> p.toIntOrNull()?.let { it in 1..65535 } != true }
                when {
                    bad != null -> "$name takes off, all-udp or ports (5060, 3478); $bad is not a port"
                    items.size > 16 -> "$name: at most 16 ports"
                    else -> null
                }
            }
            Kind.Names, Kind.Text -> null
            Kind.Host -> if (v.isEmpty() || isHostName(v)) null else "$name takes a website name like www.google.com"
            is Kind.Dec -> if (v.toDoubleOrNull()?.isFinite() == true) null else "$name takes a number"
            is Kind.Decs -> {
                val items = split(v)
                if (items.size != k.count) return "$name takes ${k.count} numbers, comma-separated"
                items.firstOrNull { it.toDoubleOrNull()?.isFinite() != true }?.let { "$name: $it is not a number" }
            }
        }
    }

    /**
     * A heads-up when a number is outside the usual range: it is still saved and sent. null when
     * it's usual, or not a number ([problem] covers that).
     */
    fun unusual(raw: String): String? {
        val v = raw.trim()
        val (odd, usual) = when (val k = kind) {
            is Kind.Num -> {
                val n = v.toIntOrNull() ?: return null
                if (k.zero && n == 0) return null
                val limit = k.limit
                if (limit != null && n !in limit) {
                    return "$n is outside the ${limit.first}-${limit.last} the engine takes, so it keeps its default " +
                        "(the iPhone does the same)."
                }
                if (n in k.range) return null
                n.toString() to "${if (k.zero) "0 or " else ""}${k.range.first}-${k.range.last}"
            }
            is Kind.Dec -> {
                val d = v.toDoubleOrNull()?.takeIf { it.isFinite() } ?: return null
                if (d in k.range) return null
                num(d) to "${num(k.range.start)}-${num(k.range.endInclusive)}"
            }
            is Kind.Decs -> {
                val out = split(v).mapNotNull { it.toDoubleOrNull() }.filter { it.isFinite() && it !in k.range }
                if (out.isEmpty()) return null
                out.joinToString(", ") { num(it) } to "${num(k.range.start)}-${num(k.range.endInclusive)}"
            }
            else -> return null
        }
        // [BBR2] / [BBR]: these ranges are built into the engine (tools/engine/cc_knobs.tsv), which
        // refuses a number outside them and keeps the protocol's; say so rather than pretend
        return if (section == "BBR2" || section == "BBR") {
            "$odd is outside the $usual the engine takes, so it keeps the protocol's value (the log says refused)."
        } else {
            "$odd is outside the usual $usual. Using it anyway."
        }
    }

    companion object {
        fun bool(v: String): Boolean? = when (v.trim().lowercase()) {
            "true", "yes", "on", "1" -> true
            "false", "no", "off", "0" -> false
            else -> null
        }

        fun split(v: String): List<String> = v.split(",").map { it.trim() }.filter { it.isNotEmpty() }

        /** 10.0 as "10", 0.1 as "0.1". */
        fun num(d: Double): String =
            if (d == Math.rint(d) && Math.abs(d) < 1e15) d.toLong().toString() else d.toString()

        fun isIP(s: String): Boolean = isIPv4(s) || isIPv6(s)

        /**
         * A website name like www.google.com: labels of letters, digits and hyphens separated by
         * dots, ending in letters (so not an IP address).
         */
        fun isHostName(s: String): Boolean {
            val labels = s.lowercase().split(".")
            if (s.length > 253 || labels.size < 2 || labels.last().none { it.isLetter() }) return false
            return labels.all { l ->
                l.length in 1..63 && !l.startsWith("-") && !l.endsWith("-") &&
                    l.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }
            }
        }

        fun isIPv4(s: String): Boolean {
            val parts = s.split(".")
            if (parts.size != 4) return false
            return parts.all { p ->
                p.isNotEmpty() && p.length <= 3 && p.all { it in '0'..'9' } &&
                    (p == "0" || !p.startsWith("0")) && p.toInt() <= 255
            }
        }

        fun isIPv6(s: String): Boolean {
            if (s.isEmpty() || !s.contains(':')) return false
            val halves = s.split("::")
            if (halves.size > 2) return false
            fun groups(part: String): List<String>? =
                if (part.isEmpty()) emptyList() else part.split(":").takeIf { g -> g.none { it.isEmpty() } }
            val head = groups(halves[0]) ?: return false
            val tail = if (halves.size == 2) groups(halves[1]) ?: return false else emptyList()
            var all = head + tail
            var count = all.size
            // an IPv4 address may end it (::ffff:1.2.3.4) and counts as two groups
            if (all.isNotEmpty() && all.last().contains('.')) {
                if (!isIPv4(all.last())) return false
                all = all.dropLast(1)
                count += 1
            }
            if (all.any { g -> g.length !in 1..4 || g.any { it !in "0123456789abcdefABCDEF" } }) return false
            return if (halves.size == 2) count <= 7 else count == 8
        }
    }
}

/** Short names for the keys the app reads. */
object K {
    const val location = "general.location"
    const val autoSwitch = "general.auto-switch"
    const val dnsServer = "general.dns-server"
    const val dnsBoost = "general.dns-boost"
    const val ipv6 = "general.ipv6"
    const val killSwitch = "general.kill-switch"
    const val goDirectAfter = "general.go-direct-after"
    const val autoReconnect = "general.auto-reconnect"
    const val reconnectInterval = "general.reconnect-interval"
    const val logLevel = "general.log-level"
    const val skipApps = "general.skip-apps"
    const val sni = "general.sni"

    const val mode = "engine.mode"
    const val faxeMTU = "engine.faxe-mtu"
    const val scheduler = "engine.scheduler"
    const val serverScheduler = "engine.server-scheduler"
    const val congestion = "engine.congestion"
    const val bbr2FastConvergence = "engine.bbr2-fast-convergence"
    const val bbr2RttvarCompensation = "engine.bbr2-rttvar-compensation"
    const val copyToEveryLine = "engine.copy-to-every-line"
    const val reorder = "engine.reorder"
    const val reorderPorts = "engine.reorder-ports"
    const val reorderProfile = "engine.reorder-profile"
    const val reorderMaxWait = "engine.reorder-max-wait-ms"
    const val tcpLane = "engine.tcp-lane"
    const val tcpLaneMode = "engine.tcp-lane-mode"
    const val tcpLaneMaxFlows = "engine.tcp-lane-max-flows"
    const val tcpLaneIdle = "engine.tcp-lane-idle-timeout"
    const val reinjection = "engine.reinjection"
    const val downloadLimit = "engine.download-limit-mbps"
    const val uploadLimit = "engine.upload-limit-mbps"
    const val followPercent = "engine.follow-percent"
    const val followWindow = "engine.follow-window-ms"
    const val followStart = "engine.follow-start-mbps"
    const val uploadBurst = "engine.upload-burst-kb"
    const val multipath = "engine.multipath"
    const val pathMTU = "engine.path-mtu"
    const val pmtud = "engine.pmtud"
    const val tunMTU = "engine.tun-mtu"
    const val uploadQueue = "engine.upload-queue"
    const val fairQueueKB = "engine.upload-fair-queue-kb"
    const val holdLimit = "engine.hold-limit"
    const val deadAfter = "engine.dead-after"
    const val rescueUploads = "engine.rescue-uploads"
    const val thinConfirmations = "engine.thin-confirmations"
    const val memoryGuard = "engine.memory-guard"
    const val tunReader = "engine.tun-reader"
    const val threadPriority = "engine.thread-priority"

    const val wifi = "lines.wifi"
    const val cellular = "lines.cellular"
    const val callLine = "lines.call-line"
    const val share = "lines.share"
    const val shareWifi = "lines.share-wifi"
    const val bluetooth = "lines.bluetooth"
    const val wifiAware = "lines.wifi-aware"
    const val awareLines = "lines.wifi-aware-lines"
    const val bothSims = "lines.both-sims"
    const val borrowCellular = "lines.borrow-cellular"
    const val borrowedLagLimit = "lines.borrowed-lag-limit-ms"
    const val keepScreenOn = "lines.keep-screen-on"
    const val pauseOnCalls = "lines.pause-on-calls"
    const val teamKey = "lines.team-key"
    const val deviceName = "lines.device-name"
}

object ProfileKeys {
    /** Sections that hold key = value settings, in the order a profile lists them. */
    val sections = listOf("General", "Engine", "Lines", "BBR2", "BBR")

    private val P = Platform.IPHONE
    private val A = Platform.ANDROID

    /** What the engine takes for a packet size (MQVPN_MTU_MIN / MAX; the engine kit refuses to start outside it). */
    private val MTU = 1280..9000

    val all: List<ProfileKey> = listOf(
        // General
        ProfileKey("General", "location", Kind.Text, null,
            "Which [Location] to use, by its name. Empty: the first one.", platform = P),
        ProfileKey("General", "backup-location", Kind.Text, null,
            "Your backup server: another [Location], on a different server, by its name. Use it by hand in Location, or let auto-switch go to it. Empty: none.", platform = P),
        ProfileKey("General", "auto-switch", Kind.Bool, "false",
            "When your server doesn't answer for 20 seconds, go to backup-location by itself. It stays there until you go back (Home), or until the backup stops answering too. Calls and downloads cut when it switches. Off: only you switch.",
            androidNote = "When your server doesn't answer for 20 seconds, go to the backup server picked in Location by itself. It stays there until you go back (Home), or until the backup stops answering too. Calls and downloads cut when it switches. Off: only you switch."),
        ProfileKey("General", "sni", Kind.Host, "www.google.com",
            "Website name the tunnel shows in its opening handshake (SNI), so the carrier sees an ordinary visit to that site instead of a VPN, as VLESS Reality does. Your phone still checks the server by the key in its server link, so any big site works. Not used for a server link without a key. Empty: the server's address, which no website shows."),
        ProfileKey("General", "dns-server", Kind.Ips, "1.1.1.1, 8.8.8.8, 1.0.0.1, 8.8.4.4",
            "DNS servers while connected, fastest first; the rest are backups. They are reached through the tunnel."),
        ProfileKey("General", "dns-boost", Kind.Bool, "true",
            "Send each DNS lookup on every line at once and use the first answer."),
        ProfileKey("General", "ipv6", Kind.Bool, "false",
            "Use IPv6 inside the tunnel when your server hands it out. Off: IPv4 only; IPv6 is blocked inside the tunnel so nothing goes around it."),
        ProfileKey("General", "kill-switch", Kind.Bool, "false",
            "Block all internet while the tunnel is down or reconnecting (turns on include-all-networks).",
            platform = P),
        ProfileKey("General", "go-direct-after", Kind.Num(5..600, zero = true), "15",
            "When your server can't be reached for this many seconds, traffic goes direct (outside the tunnel, so your carrier sees it) until the server is back, then goes back in by itself. 0: off, traffic waits for the tunnel. Never with kill-switch, nor with include-all-networks (iOS sends everything into the tunnel then).",
            androidNote = "When your server can't be reached for this many seconds, traffic goes direct (outside the tunnel, so your carrier sees it) until the server is back, then goes back in by itself. 0: off, traffic waits for the tunnel. Not with Android's Block connections without VPN, which blocks everything outside the tunnel."),
        ProfileKey("General", "include-all-networks", Kind.Bool, "false",
            "Send every app through the tunnel, even apps that try to skip VPNs. Can break AirDrop and some Apple features.",
            platform = P),
        ProfileKey("General", "exclude-local-networks", Kind.Bool, "true",
            "With include-all-networks: your local network (printers, the S26 hotspot, line sharing) stays outside the tunnel.",
            platform = P),
        ProfileKey("General", "exclude-apns", Kind.Bool, "true",
            "With include-all-networks: Apple push notifications stay outside the tunnel. iOS 16.4 and later.",
            platform = P),
        ProfileKey("General", "exclude-cellular-services", Kind.Bool, "true",
            "With include-all-networks: VoLTE and Wi-Fi calling stay outside the tunnel. iOS 16.4 and later.",
            platform = P),
        ProfileKey("General", "exclude-device-communication", Kind.Bool, "true",
            "With include-all-networks: connections to devices over USB or Wi-Fi (CarPlay, Xcode) stay outside. iOS 17.4 and later.",
            platform = P),
        ProfileKey("General", "enforce-routes", Kind.Bool, "false",
            "Traffic for the tunnel's addresses goes into the tunnel even when the Wi-Fi claims the same addresses.",
            platform = P),
        ProfileKey("General", "disconnect-on-sleep", Kind.Bool, "false",
            "Disconnect while the phone sleeps.", platform = P),
        ProfileKey("General", "auto-reconnect", Kind.Bool, "true",
            "Reconnect by itself after the tunnel drops."),
        ProfileKey("General", "reconnect-interval", Kind.Num(1..300, zero = false), "5",
            "Seconds between reconnect attempts."),
        ProfileKey("General", "on-demand", Kind.Bool, "false",
            "Always on: iOS connects Bondtun by itself whenever there is internet. Turning Bondtun off in the app pauses this until you connect again.",
            platform = P),
        ProfileKey("General", "pause-on-wifi", Kind.Names, "",
            "With on-demand: stay off while on these Wi-Fi networks (names, comma separated).", platform = P),
        ProfileKey("General", "pause-on-cellular", Kind.Bool, "false",
            "With on-demand: stay off while only cellular is available.", platform = P),
        ProfileKey("General", "log-level", Kind.Choice(listOf("debug", "info", "warn", "error")), null,
            "How much the engine writes to the phone's log.",
            androidDefault = "warn",
            androidNote = "How much the engine writes to More → Log. warn: only errors and problems (lines dropping, reconnects failing). info: also routine chatter, such as \"stable for 30s\" every 30 seconds per line. debug: everything, for chasing a bug."),
        ProfileKey("General", "skip-apps", Kind.Names, "",
            "Apps that skip the VPN and use this phone's normal connection (banking, payment and carrier apps that refuse VPNs). Package names, comma separated; easier from Apps that skip the VPN.",
            platform = A),

        // Engine: the limits first, in plain view (download, upload and follow-%)
        ProfileKey("Engine", "download-limit-mbps", Kind.Num(1..80000, zero = true), null,
            "Cap on the tunnel's download speed in Mbit/s; 0 means no cap. Unset: 1000 while the TCP lane is on."),
        ProfileKey("Engine", "upload-limit-mbps", Kind.Num(1..80000, zero = true), null,
            "Cap on what the tunnel sends (uploads) in Mbit/s, whatever the congestion setting. Just under your lines' real upload speed keeps them full with no queue and no loss. 0 or unset: no cap."),
        ProfileKey("Engine", "follow-percent", Kind.Num(1..1000, zero = true), null,
            "Uploads at this percent of what the server confirmed getting lately (the best 100 ms of follow-window-ms), whatever the congestion setting. Over 100 keeps finding more speed as the lines allow; 100 holds; under 100 slows down. With upload-limit-mbps the lower one wins. 0 or unset: off."),
        ProfileKey("Engine", "follow-window-ms", Kind.Num(100..10000, zero = false), "1000",
            "How far back follow-percent looks for the best speed that got through, in ms. Longer keeps a good speed through short dips."),
        ProfileKey("Engine", "follow-start-mbps", Kind.Num(1..10000, zero = false), "10",
            "Where follow-percent starts when nothing got through lately (a new connection, or after a pause), in Mbit/s."),
        ProfileKey("Engine", "upload-burst-kb", Kind.Num(2..65536, zero = false), "64",
            "What goes out at once before upload-limit-mbps or follow-percent paces it, in KB: smaller uploads go instantly."),
        ProfileKey("Engine", "mode", Kind.Choice(listOf("bond-tun", "faxe-tun")), "bond-tun",
            "bond-tun: packets inside the tunnel are as big as one packet on the lines. faxe-tun: TCP on the TCP lane moves in bigger packets inside the tunnel (faxe-mtu), so the phone handles several times fewer packets; everything else stays line-sized. faxe-tun turns the TCP lane on, and runs as bond-tun on exits through your server.",
            advanced = true),
        ProfileKey("Engine", "faxe-mtu", Kind.Num(1280..9000, zero = false), "4064",
            "faxe-tun's packet size inside the tunnel. The iPhone's tunnel takes at most 4064, so bigger values use 4064.",
            advanced = true,
            androidDefault = "9000",
            androidNote = "faxe-tun's packet size inside the tunnel, 1280 to 9000 (9000 is the TCP lane's ceiling)."),
        ProfileKey("Engine", "scheduler", Kind.Choice(listOf("wlb-udp-pin", "wlb", "minrtt", "failover", "backup-fec")),
            "wlb-udp-pin",
            "How traffic is split across lines. wlb-udp-pin: every line works, each connection and call stays on one line. wlb: same, but UDP packets are spread across lines. minrtt: the fastest line first. failover: lines set to backup wait until the others fail. backup-fec: failover plus error correction."),
        ProfileKey("Engine", "server-scheduler", Kind.Bool, "true",
            "Ask your server to split your downloads the same way."),
        ProfileKey("Engine", "congestion", Kind.Choice(listOf("auto", "bbr2", "bbr", "cubic", "none")), "auto",
            "How hard each line is pushed. auto: bbr while packets are copied onto every line, otherwise bbr2. none: no limit (testing only)."),
        ProfileKey("Engine", "bbr2-fast-convergence", Kind.Bool, null,
            "BBRv2 reacts faster when a line's delay rises. Unset: the engine's default.", advanced = true),
        ProfileKey("Engine", "bbr2-rttvar-compensation", Kind.Bool, null,
            "BBRv2 leaves extra room for lines whose delay jumps around. Unset: the engine's default (on).", advanced = true),
        ProfileKey("Engine", "copy-to-every-line", Kind.CopyPorts, "off",
            "Copy outgoing UDP packets onto every line; the first copy to arrive wins. off, all-udp, or ports (5060, 3478). BOOST rules and dns-boost add their ports. At most 16 ports in all."),
        ProfileKey("Engine", "reorder", Kind.Bool, "true",
            "Hold packets that arrive out of order for a moment on reorder-ports, so video and web don't stutter."),
        ProfileKey("Engine", "reorder-ports", Kind.Ports, "443",
            "UDP ports the reorder buffer watches (443 is QUIC video and web). At most 16."),
        ProfileKey("Engine", "reorder-profile", Kind.Choice(listOf("cellular-bond", "fiber-lte")), "cellular-bond",
            "Reorder tuning: cellular-bond for phone lines, fiber-lte for a wired line plus cellular."),
        ProfileKey("Engine", "reorder-max-wait-ms", Kind.Num(1..2000, zero = false), null,
            "Longest a packet is held waiting for earlier ones, in ms. Unset: the profile's own value.", advanced = true),
        ProfileKey("Engine", "tcp-lane", Kind.Bool, "false",
            "Carry each TCP connection as its own stream across the lines. It holds uploads in a large buffer on this phone, so the delay during uploads rises."),
        ProfileKey("Engine", "tcp-lane-mode", Kind.Choice(listOf("auto", "stream", "raw")), "auto",
            "auto: the TCP lane only while 2 or more lines are up.", advanced = true),
        ProfileKey("Engine", "tcp-lane-max-flows", Kind.Num(1..64, zero = false), "64",
            "Most TCP connections the lane carries at once.", advanced = true),
        ProfileKey("Engine", "tcp-lane-idle-timeout", Kind.Num(10..3600, zero = false), "300",
            "Seconds before an idle TCP connection in the lane is closed.", advanced = true),
        ProfileKey("Engine", "reinjection", Kind.Choice(listOf("off", "deadline", "idle")), null,
            "TCP lane only: send late data again on another line. deadline: when it runs late; idle: whenever a line is idle.",
            advanced = true),
        ProfileKey("Engine", "multipath", Kind.Bool, "true",
            "Use several lines at once. Off: one line at a time."),
        ProfileKey("Engine", "path-mtu", Kind.Num(1280..1500, zero = true, limit = MTU), "0",
            "Largest packet the lines carry. 0: the engine's default (1400). Try 1350 when a line is already inside another VPN."),
        ProfileKey("Engine", "pmtud", Kind.Bool, "false",
            "Find the largest packet each line carries by itself (your server must allow it too)."),
        ProfileKey("Engine", "tun-mtu", Kind.Num(1280..9000, zero = true, limit = MTU), null,
            "Largest packet apps may send into the tunnel. 0: automatic.", advanced = true),
        ProfileKey("Engine", "upload-queue", Kind.Num(8..1024, zero = false), "32",
            "Packets that may wait in the one shared line before each connection takes turns. Lower: calls and games skip ahead of uploads sooner. Higher: a little more top speed on fast lines."),
        ProfileKey("Engine", "upload-fair-queue-kb", Kind.Num(16..4096, zero = false), "256",
            "Most data (KB) waiting in the take-turns queue before the biggest sender loses packets.", advanced = true),
        ProfileKey("Engine", "hold-limit", Kind.Num(2..64, zero = false), "16",
            "Most memory (MB) for upload packets the tunnel holds: waiting, or sent and not yet confirmed. At the limit, apps wait for room instead of piling more in. The iPhone's tunnel has 50 MB in all, so keep this well under it; the engine's own limit is about 35.",
            androidDefault = "35",
            androidNote = "Most memory (MB) for upload packets the tunnel holds: waiting, or sent and not yet confirmed. At the limit, apps wait for room instead of piling more in. 35 is about the engine's own limit; lower it to keep less waiting."),
        ProfileKey("Engine", "dead-after", Kind.Num(20..120, zero = false), "20",
            "Seconds without hearing from your server before the connection counts as dead and reconnects. Default 20, so a phone whose carrier changes its address (T-Mobile does) reconnects in seconds instead of sitting dead for 2 minutes. Lower finds a dead server or dead lines sooner; the phone then sends a tiny keepalive every 15 s so a quiet connection isn't taken for dead. 20 to 120."),
        ProfileKey("Engine", "rescue-uploads", Kind.Bool, "true",
            "When one line can barely send, an upload stuck on it is sent again on a better line, and new uploads keep off it until it recovers. Off: uploads go as they did before this was added."),
        ProfileKey("Engine", "thin-confirmations", Kind.Bool, "true",
            "Confirm downloads about four times a round trip instead of every second packet, so they don't fill a weak upload. Off: as it was before this was added."),
        ProfileKey("Engine", "memory-guard", Kind.Num(16..48, zero = true), "44",
            "When the tunnel's memory reaches this (MB) and is still climbing, it stops taking new packets for a moment instead of letting iOS end it at 50. 0: off.",
            platform = P),
        ProfileKey("Engine", "tun-reader", Kind.Choice(listOf("engine", "sdk")), "engine",
            "How this phone reads what apps send into the tunnel. engine: the engine's own thread reads it along with the lines, everything waiting at once, and a packet the lines can't take yet waits for them instead of being dropped. sdk: the engine kit's reader, which hands packets over through two more threads.",
            platform = A),
        ProfileKey("Engine", "thread-priority", Kind.Num(-20..19, zero = false), null,
            "Priority of the engine's thread, which sends and receives every packet (and reads the tunnel, with tun-reader engine), as Linux nice: -20 most urgent, 0 normal, 19 least. Unset: as Android starts it. If Android refuses a value, the log says so.",
            platform = A),

        // Lines
        ProfileKey("Lines", "wifi", Kind.Choice(listOf("on", "off", "backup")), "on",
            "Use this phone's Wi-Fi as a line. backup: with scheduler failover or backup-fec, it waits until the others fail."),
        ProfileKey("Lines", "cellular", Kind.Choice(listOf("on", "off", "backup")), "on",
            "Use this phone's cellular as a line. backup: as for wifi.",
            androidNote = "Use this phone's mobile data as a line. backup: as for wifi. If it never shows on Home while you're on Wi-Fi, turn on Settings → Developer options → Mobile data always active."),
        ProfileKey("Lines", "bluetooth", Kind.Choice(listOf("on", "off")), "on",
            "Internet over Bluetooth as an extra line, whenever it is connected. It adds to uploads; downloads and calls stay on the faster lines, unless none of them works."),
        ProfileKey("Lines", "wifi-aware", Kind.Bool, "false",
            "The Wi-Fi Aware test: can your devices link to each other with no hotspot? On: More → Switches shows the test, which runs only when you start it. The lines have their own setting, wifi-aware-lines."),
        ProfileKey("Lines", "wifi-aware-lines", Kind.Choice(listOf("off", "answer", "connect")), "off",
            "Share lines straight between iPhones and iPads over Wi-Fi Aware, with no hotspot. Pair them first in the Wi-Fi Aware test. answer on one device, connect on the others: two that do the same don't link. New, and not proven with the phone locked. Uses more battery. The S26 doesn't have it.", platform = P),
        ProfileKey("Lines", "call-line", Kind.Choice(listOf("cellular", "wifi", "borrowed", "auto", "off")), "cellular",
            "The line a SIP call runs on, sound and signalling: cellular (this phone's own), wifi, borrowed, or auto (the least delay). The call stays there and moves only if that line dies; while you talk, everything else uses your other lines, if they can carry it. If the line you pick isn't there, it's the one with the least delay. off: a call is placed like any other traffic. Covers calls through the tunnel (SIP apps on UDP), not the phone's regular calls."),
        ProfileKey("Lines", "borrow", Kind.Bool, "true",
            "Use lines your other devices share (same team key, same Wi-Fi).", platform = P),
        ProfileKey("Lines", "borrowed-lines", Kind.Choice(listOf("on", "backup")), "on",
            "backup: borrowed lines only carry traffic when this phone's own lines fail.", platform = P),
        ProfileKey("Lines", "borrowed-lag-limit-ms", Kind.Num(200..10000, zero = true), "1000",
            "A borrowed line whose delay stays at least this many ms, and 3× your best other line, for 5 seconds is benched: 30 s the first time, longer if it keeps going bad (up to 5 min). Never while it's your only good line. 0: never bench."),
        ProfileKey("Lines", "share", Kind.Bool, "false",
            "Lend this phone's cellular to your other devices on the same Wi-Fi.",
            androidDefault = "true",
            androidNote = "Lend this phone's lines to your other devices (same team key, on this phone's hotspot or Wi-Fi). Cellular is always lent; share-wifi lends Wi-Fi too."),
        ProfileKey("Lines", "share-wifi", Kind.Bool, "false",
            "Lend this phone's Wi-Fi as well as its cellular. Only helps devices that aren't on the same Wi-Fi.",
            platform = A),
        ProfileKey("Lines", "borrow-cellular", Kind.Bool, "false",
            "Bond an iPhone's or iPad's cellular as one more line for this phone. It uses that device's data. It has to be on this phone's Wi-Fi hotspot (or the same Wi-Fi), with the same team key and Lines → Share this device's cellular on. Two devices need two different names.",
            platform = A),
        ProfileKey("Lines", "pause-on-calls", Kind.Bool, "true",
            "While this phone rings or is on a call (a regular call or an app call), it stops lending its lines, and starts again 5 seconds after the call ends: the call gets the radio to itself.",
            platform = A),
        ProfileKey("Lines", "keep-screen-on", Kind.Bool, "true",
            "While Bondtun is on and open, the screen stays on (no timeout) and dims after a minute untouched; a touch brings it back. Android only keeps Wi-Fi fully awake for an app open on screen, and the lines this phone lends stall when its Wi-Fi naps.",
            platform = A),
        ProfileKey("Lines", "both-sims", Kind.Bool, "false",
            "Experimental: the other SIM's data as one more line, next to the data SIM's. Needs the one-time \"Both SIMs\" paste in Shizuku (SETUP.md) and a modem that runs both SIMs' data at once. If the data SIM loses its line because of it, Bondtun lets the other SIM go for that connection. The other SIM carries bulk like any line, so don't use it with a capped SIM.",
            platform = A),
        ProfileKey("Lines", "team-key", Kind.Text, "",
            "The same key on every device and in Bondtun on the S26; it keeps strangers off your lines.",
            androidNote = "The same key as Lines → Team key on the iPhones and iPad. It lets them use this phone's lines; anyone with it can, so treat it like a password."),
        ProfileKey("Lines", "device-name", Kind.Text, "iPhone",
            "The name your other devices see for this one.",
            androidDefault = "Android",
            androidNote = "The name your other devices see for this phone (as “name cell”). Keep it short: 12 letters at most."),
        ProfileKey("Lines", "peers", Kind.Ips, "",
            "Extra addresses to look for sharing devices at, besides the Wi-Fi scan.", platform = P),

        // BBR2: how this phone sends while congestion is bbr2. Nothing is preset:
        // a number left unset keeps the protocol's own (protocolValue, shown only).
        ProfileKey("BBR2", "startup-gain", Kind.Dec(0.1..10.0), null,
            "Start-up: sends at its speed estimate × this, to find the line's top speed fast. Protocol: 2.885.", protocolValue = "2.885"),
        ProfileKey("BBR2", "startup-cwnd-gain", Kind.Dec(0.1..10.0), null,
            "Start-up: data allowed in flight, × speed × round trip. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR2", "startup-gain-on-loss", Kind.Dec(0.1..10.0), null,
            "Start-up, while recovering from a loss: sends at speed × this. Protocol: 1.5.", protocolValue = "1.5"),
        ProfileKey("BBR2", "startup-loss-events", Kind.Num(0..15, zero = false), null,
            "Start-up ends early after this many losses in one round trip, if loss is also over loss-threshold. 0: loss never ends start-up. Protocol: 8.", protocolValue = "8"),
        ProfileKey("BBR2", "full-growth", Kind.Dec(1.0..5.0), null,
            "Start-up goes on while the speed it measures grows by this factor each round trip (1.25 = 25%). Protocol: 1.25.", protocolValue = "1.25"),
        ProfileKey("BBR2", "full-rounds", Kind.Num(1..100, zero = false), null,
            "Start-up ends after this many round trips without that growth. Protocol: 3.", protocolValue = "3"),
        ProfileKey("BBR2", "drain-gain", Kind.Dec(0.05..2.0), null,
            "Right after start-up: sends at speed × this to empty the queue start-up built. Protocol: 0.75.", protocolValue = "0.75"),
        ProfileKey("BBR2", "cwnd-gain", Kind.Dec(0.5..20.0), null,
            "After start-up: data allowed in flight, × speed × round trip. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR2", "pacing-gains", Kind.Decs(8, 0.1..5.0), null,
            "The 8-step cycle after start-up, speed × each step: over 1 probes for more, under 1 drains, 1 cruises. Protocol: 1.25, 0.75, 1, 1, 1.1, 1, 1, 1.", protocolValue = "1.25, 0.75, 1, 1, 1.1, 1, 1, 1"),
        ProfileKey("BBR2", "probe-up-gain", Kind.Dec(1.0..5.0), null,
            "While probing for more speed: sends at speed × this. Protocol: 1.25.", protocolValue = "1.25"),
        ProfileKey("BBR2", "probe-wait-ms", Kind.Num(0..600000, zero = false), null,
            "Shortest wait between probes for more speed, ms. Protocol: 2000.", protocolValue = "2000"),
        ProfileKey("BBR2", "probe-wait-random-ms", Kind.Num(1..600000, zero = false), null,
            "Plus up to this many ms more, at random. Protocol: 1000.", protocolValue = "1000"),
        ProfileKey("BBR2", "probe-max-rounds", Kind.Num(1..10000, zero = false), null,
            "Probes at least every this many round trips. Protocol: 63.", protocolValue = "63"),
        ProfileKey("BBR2", "probe-random-rounds", Kind.Num(1..10000, zero = false), null,
            "Starts each wait a random 0 to this−1 round trips in, so probes don't line up. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR2", "probe-reno-gain", Kind.Dec(0.0..100.0), null,
            "Also probes as often as Reno would refill the line, × this (whole numbers). 0: off. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "loss-threshold", Kind.Dec(0.0..100.0), null,
            "Loss (%) during a probe that it treats as a full line and backs off for. Loss from radio noise above this holds it down. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR2", "loss-backoff", Kind.Dec(0.0..1.0), null,
            "On loss, cuts its speed and in-flight limits by this share (0.3 = 30%). Protocol: 0.3.", protocolValue = "0.3"),
        ProfileKey("BBR2", "headroom", Kind.Dec(0.0..100.0), null,
            "Stays this % under the in-flight level where loss began, leaving room for other traffic. Protocol: 15.", protocolValue = "15"),
        ProfileKey("BBR2", "refill-and-increase", Kind.Num(0..100000000, zero = false), null,
            "Bytes added to its in-flight ceiling each time it refills before probing. Protocol: 0.", protocolValue = "0"),
        ProfileKey("BBR2", "min-rtt-window-ms", Kind.Num(1..600000, zero = false), null,
            "How long the lowest delay it saw stays its baseline, ms. Protocol: 2500.", protocolValue = "2500"),
        ProfileKey("BBR2", "probe-rtt-every-ms", Kind.Num(1..600000, zero = false), null,
            "How often it slows down to measure the lowest delay again, ms. Protocol: 2500.", protocolValue = "2500"),
        ProfileKey("BBR2", "probe-rtt-ms", Kind.Num(0..60000, zero = false), null,
            "How long each of those slow-downs lasts, ms. Protocol: 200.", protocolValue = "200"),
        ProfileKey("BBR2", "probe-rtt-gain", Kind.Dec(0.05..1.0), null,
            "Data in flight during that slow-down, × the usual amount. Protocol: 0.75.", protocolValue = "0.75"),
        ProfileKey("BBR2", "initial-cwnd", Kind.Num(2..100000, zero = false), null,
            "Packets it sends before the first answer comes back. Protocol: 32.", protocolValue = "32"),
        ProfileKey("BBR2", "min-cwnd", Kind.Num(1..100000, zero = false), null,
            "Fewest packets it ever keeps in flight. Protocol: 4.", protocolValue = "4"),
        ProfileKey("BBR2", "extra-ack-gain", Kind.Num(0..100, zero = false), null,
            "Extra in-flight room for answers that arrive in bursts (common on Wi-Fi and cellular), × the burst it measures. 0: none. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "extra-ack-max-ms", Kind.Dec(0.0..10000.0), null,
            "Most extra room for bursty answers, in ms of sending. Protocol: 100.", protocolValue = "100"),
        ProfileKey("BBR2", "extra-ack-rounds", Kind.Num(1..100, zero = false), null,
            "Round trips that burst measurement covers. Protocol: 5.", protocolValue = "5"),
        ProfileKey("BBR2", "extra-ack-rounds-startup", Kind.Num(1..100, zero = false), null,
            "The same, while starting up. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "extra-ack-in-startup", Kind.Bool, null,
            "Allows that extra room while starting up. Protocol: true.", protocolValue = "true"),
        ProfileKey("BBR2", "ack-epoch-reset", Kind.Num(1..2000000000, zero = false), null,
            "Bytes after which the burst measurement starts over. Protocol: 1048580.", protocolValue = "1048580"),
        ProfileKey("BBR2", "pacing-margin", Kind.Dec(0.0..50.0), null,
            "Sends this % under its speed estimate. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "max-rtt-rounds", Kind.Num(1..1000, zero = false), null,
            "Round trips its highest-delay measurement covers (for delay compensation). Protocol: 5.", protocolValue = "5"),
        ProfileKey("BBR2", "rtt-comp-startup", Kind.Dec(0.0..100.0), null,
            "Delay compensation, start-up: adds in-flight room once delay passes the lowest delay × (1 + this). Needs bbr2-rttvar-compensation on. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR2", "rtt-comp", Kind.Dec(0.0..100.0), null,
            "Delay compensation after start-up: the same, × (1 + this). Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "rtt-comp-cwnd", Kind.Dec(0.0..100.0), null,
            "How much room delay compensation adds, × the delay swing. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR2", "fast-conv-rounds", Kind.Num(0..1000, zero = false), null,
            "Fast convergence: waits this many round trips plus 1 between probes. Needs bbr2-fast-convergence on. Protocol: 4.", protocolValue = "4"),
        ProfileKey("BBR2", "fast-conv-random-rounds", Kind.Num(1..1000, zero = false), null,
            "Fast convergence: plus up to this many more at random. Protocol: 4.", protocolValue = "4"),
        ProfileKey("BBR2", "fast-conv-rtt", Kind.Dec(1.0..100.0), null,
            "Fast convergence: a delay this × the lowest delay counts as a queue forming. Protocol: 1.25.", protocolValue = "1.25"),
        ProfileKey("BBR2", "fast-conv-jitter-us", Kind.Dec(0.0..1000000.0), null,
            "Fast convergence: delay jitter it ignores, µs. Protocol: 2000.", protocolValue = "2000"),
        ProfileKey("BBR2", "fast-conv-again", Kind.Dec(1.0..100.0), null,
            "Fast convergence: a speed rise of this × the last one starts a new probe right away. Protocol: 1.2.", protocolValue = "1.2"),
        ProfileKey("BBR2", "max-queue-ms", Kind.Num(0..10000, zero = false), null,
            "How long data may wait on one line, ms, so a full line doesn't slow the rest. Uploads only. 0: no limit, as the protocol. Bondtun: 100.", protocolValue = "100"),

        // BBR: the same for congestion bbr.
        ProfileKey("BBR", "startup-gain", Kind.Dec(0.1..10.0), null,
            "Start-up: sends at its speed estimate × this, to find the line's top speed fast. Protocol: 2.885.", protocolValue = "2.885"),
        ProfileKey("BBR", "startup-cwnd-gain", Kind.Dec(0.1..10.0), null,
            "Start-up: data allowed in flight, × speed × round trip. Protocol: 2.885.", protocolValue = "2.885"),
        ProfileKey("BBR", "slow-startup-on-loss", Kind.Bool, null,
            "Start-up slows to startup-gain-on-loss while it recovers from a loss. Protocol: false.", protocolValue = "false"),
        ProfileKey("BBR", "startup-gain-on-loss", Kind.Dec(0.1..10.0), null,
            "Start-up while recovering from a loss, with slow-startup-on-loss on: sends at speed × this. Protocol: 1.5.", protocolValue = "1.5"),
        ProfileKey("BBR", "full-growth", Kind.Dec(1.0..5.0), null,
            "Start-up goes on while the speed it measures grows by this factor each round trip (1.1 = 10%). Protocol: 1.1.", protocolValue = "1.1"),
        ProfileKey("BBR", "full-rounds", Kind.Num(1..100, zero = false), null,
            "Start-up ends after this many round trips without that growth. Protocol: 3.", protocolValue = "3"),
        ProfileKey("BBR", "drain-gain", Kind.Dec(0.05..2.0), null,
            "Right after start-up: sends at speed × this to empty the queue start-up built. Protocol: 0.3466.", protocolValue = "0.3466"),
        ProfileKey("BBR", "cwnd-gain", Kind.Dec(0.5..20.0), null,
            "After start-up: data allowed in flight, × speed × round trip. Protocol: 2.5.", protocolValue = "2.5"),
        ProfileKey("BBR", "pacing-gains", Kind.Decs(8, 0.1..5.0), null,
            "The 8-step cycle after start-up, speed × each step: over 1 probes for more, under 1 drains, 1 cruises. Protocol: 1.25, 0.75, 1, 1, 1, 1, 1, 1.", protocolValue = "1.25, 0.75, 1, 1, 1, 1, 1, 1"),
        ProfileKey("BBR", "bw-window-rounds", Kind.Num(1..1000, zero = false), null,
            "Round trips its top-speed measurement covers. Protocol: 10.", protocolValue = "10"),
        ProfileKey("BBR", "min-rtt-window-ms", Kind.Num(1..600000, zero = false), null,
            "How long the lowest delay it saw stays its baseline, ms. Protocol: 10000.", protocolValue = "10000"),
        ProfileKey("BBR", "probe-rtt-every-ms", Kind.Num(1..600000, zero = false), null,
            "How often it slows down to measure the lowest delay again, ms. Protocol: 10000.", protocolValue = "10000"),
        ProfileKey("BBR", "probe-rtt-ms", Kind.Num(0..60000, zero = false), null,
            "How long each of those slow-downs lasts, ms. Protocol: 100.", protocolValue = "100"),
        ProfileKey("BBR", "probe-rtt-gain", Kind.Dec(0.05..1.0), null,
            "Data in flight during that slow-down, × the usual amount. Protocol: 0.75.", protocolValue = "0.75"),
        ProfileKey("BBR", "initial-rtt-ms", Kind.Num(1..10000, zero = false), null,
            "Delay it assumes before the first measurement, ms. Protocol: 100.", protocolValue = "100"),
        ProfileKey("BBR", "initial-cwnd", Kind.Num(2..100000, zero = false), null,
            "Packets it sends before the first answer comes back. Protocol: 10.", protocolValue = "10"),
        ProfileKey("BBR", "min-cwnd", Kind.Num(1..100000, zero = false), null,
            "Fewest packets it ever keeps in flight. Protocol: 4.", protocolValue = "4"),
        ProfileKey("BBR", "extra-ack-gain", Kind.Num(0..100, zero = false), null,
            "Extra in-flight room for answers that arrive in bursts (common on Wi-Fi and cellular), × the burst it measures. 0: none. Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR", "extra-ack-max-ms", Kind.Dec(0.0..10000.0), null,
            "Most extra room for bursty answers, in ms of sending. Protocol: 200.", protocolValue = "200"),
        ProfileKey("BBR", "extra-ack-rounds", Kind.Num(1..100, zero = false), null,
            "Round trips that burst measurement covers. Protocol: 5.", protocolValue = "5"),
        ProfileKey("BBR", "extra-ack-rounds-startup", Kind.Num(1..100, zero = false), null,
            "The same, while starting up. Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR", "extra-ack-in-startup", Kind.Bool, null,
            "Allows that extra room while starting up. Protocol: true.", protocolValue = "true"),
        ProfileKey("BBR", "ack-epoch-reset", Kind.Num(1..2000000000, zero = false), null,
            "Bytes after which the burst measurement starts over. Protocol: 1505760000.", protocolValue = "1505760000"),
        ProfileKey("BBR", "pacing-margin", Kind.Dec(0.0..50.0), null,
            "Sends this % under its speed estimate. Protocol: 0.", protocolValue = "0"),
        ProfileKey("BBR", "max-rtt-rounds", Kind.Dec(1.0..1000.0), null,
            "Round trips its highest-delay measurement covers (for delay compensation). Protocol: 5.", protocolValue = "5"),
        ProfileKey("BBR", "rtt-comp-startup", Kind.Dec(0.0..100.0), null,
            "Delay compensation, start-up: adds in-flight room once delay passes the lowest delay × (1 + this). Protocol: 2.", protocolValue = "2"),
        ProfileKey("BBR", "rtt-comp", Kind.Dec(0.0..100.0), null,
            "Delay compensation after start-up: the same, × (1 + this). Protocol: 1.", protocolValue = "1"),
        ProfileKey("BBR", "rtt-comp-cwnd", Kind.Dec(0.0..100.0), null,
            "How much room delay compensation adds, × the delay swing. Protocol: 1.", protocolValue = "1"),
    )

    val byId: Map<String, ProfileKey> = all.associateBy { it.id }

    fun keys(section: String): List<ProfileKey> = all.filter { it.section == section }

    /** The keys this phone uses, in profile order. */
    fun onThisPhone(section: String): List<ProfileKey> = keys(section).filter { it.onThisPhone }
}
