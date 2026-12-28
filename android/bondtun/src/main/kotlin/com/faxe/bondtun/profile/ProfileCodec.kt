// Bondtun profiles on this phone: the same Surge-style text files as the
// iPhone's (ios/App/Profile.swift).
//
//   [General] / [Engine] / [Lines]   key = value settings (ProfileKeys.kt)
//   [Rule]                           TYPE,VALUE,POLICY lines
//   [Location]                       Name = mqvpn://… lines
//
// Reading is lenient: a bad line becomes a diagnostic and the setting keeps
// its default. On this phone, BOOST rules work (their ports are copied onto
// every line); DIRECT and REJECT rules are kept in the file for the iPhone.
// Locations live in the Location tab; links in a pasted profile are added there.
package com.faxe.bondtun.profile

data class Diagnostic(
    /** 1-based line number; 0 = the profile as a whole. */
    val line: Int,
    val message: String,
    val isError: Boolean,
)

enum class RuleKind(val tag: String) {
    DOMAIN_SUFFIX("DOMAIN-SUFFIX"), DOMAIN("DOMAIN"), IP_RANGE("IP-CIDR"), PORT("DST-PORT");

    val actions: List<RuleAction>
        get() = if (this == PORT) listOf(RuleAction.BOOST) else listOf(RuleAction.DIRECT, RuleAction.REJECT)
}

enum class RuleAction { DIRECT, REJECT, BOOST }

data class Rule(val kind: RuleKind, val value: String, val action: RuleAction, val enabled: Boolean = true)

object Cidr {
    /** "1.2.3.4" -> "1.2.3.4/32"; null when it is not an address or a range. */
    fun normalize(s: String): String? {
        val parts = s.trim().split("/", limit = 2)
        val host = parts[0]
        val v6 = host.contains(':')
        if (v6 && !ProfileKey.isIPv6(host)) return null
        if (!v6 && !ProfileKey.isIPv4(host)) return null
        val max = if (v6) 128 else 32
        if (parts.size == 2) {
            val p = parts[1].trim().toIntOrNull() ?: return null
            if (p !in 0..max) return null
            return "$host/$p"
        }
        return "$host/$max"
    }
}

object ProfileLines {
    sealed class RuleResult {
        data class Ok(val rule: Rule) : RuleResult()
        data class Bad(val message: String) : RuleResult()
    }

    /** null: not a rule. */
    fun parseRule(text: String): RuleResult? {
        val parts = text.split(",").map { it.trim() }
        if (parts.size < 3) return null
        val kind = when (parts[0].uppercase()) {
            "DOMAIN-SUFFIX" -> RuleKind.DOMAIN_SUFFIX
            "DOMAIN" -> RuleKind.DOMAIN
            "IP-CIDR", "IP-CIDR6" -> RuleKind.IP_RANGE
            "DST-PORT", "DEST-PORT", "PORT" -> RuleKind.PORT
            else -> return null
        }
        val action = when (parts[2].uppercase()) {
            "DIRECT" -> RuleAction.DIRECT
            "REJECT", "BLOCK", "REJECT-DROP", "REJECT-TINYGIF", "REJECT-NO-DROP" -> RuleAction.REJECT
            "BOOST", "CALL-BOOST" -> RuleAction.BOOST
            else -> return RuleResult.Bad("policy ${parts[2]} isn't one Bondtun has: use DIRECT, REJECT or BOOST")
        }
        if (action !in kind.actions) {
            return RuleResult.Bad(
                if (kind == RuleKind.PORT) "DST-PORT rules take BOOST" else "${kind.tag} rules take DIRECT or REJECT",
            )
        }
        valueProblem(kind, parts[1])?.let { return RuleResult.Bad(it) }
        return RuleResult.Ok(Rule(kind, parts[1], action))
    }

    /** null = valid; otherwise what is wrong, in plain words. */
    fun valueProblem(kind: RuleKind, value: String): String? {
        val v = value.trim()
        if (v.isEmpty()) return "Enter a value."
        return when (kind) {
            RuleKind.DOMAIN, RuleKind.DOMAIN_SUFFIX -> {
                val ok = v.contains('.') && !v.contains(' ') && !v.contains('/') && !v.contains(':')
                if (ok) null else "Enter a website name like chase.com (no https://)."
            }
            RuleKind.IP_RANGE ->
                if (Cidr.normalize(v) == null) "Enter an address like 1.2.3.4 or a range like 17.0.0.0/8." else null
            RuleKind.PORT ->
                if (v.toIntOrNull()?.let { it in 1..65535 } == true) null else "Enter a port number from 1 to 65535."
        }
    }
}

object ProfileCodec {
    data class Parsed(
        /** Settings the profile sets, by key id ("engine.path-mtu"), as written. */
        val values: Map<String, String>,
        val rules: List<Rule>,
        /** [Location] lines as (name, link). */
        val locations: List<Pair<String, String>>,
        val diagnostics: List<Diagnostic>,
    )

    fun parse(text: String): Parsed {
        val doc = ProfileDocument(text)
        val values = linkedMapOf<String, String>()
        val rules = mutableListOf<Rule>()
        val locations = mutableListOf<Pair<String, String>>()
        val diags = mutableListOf<Diagnostic>()
        fun warn(i: Int, m: String) { diags += Diagnostic(i + 1, m, false) }
        fun fail(i: Int, m: String) { diags += Diagnostic(i + 1, m, true) }

        for (s in doc.sections()) {
            val section = s.name.lowercase()
            if (s.header < 0) {
                for (i in s.body) {
                    val l = doc.lines[i]
                    if (ProfileDocument.trimmed(l).isNotEmpty() && !ProfileDocument.isComment(l)) {
                        warn(i, "This line is outside any [section], so it's ignored.")
                    }
                }
                continue
            }
            when (section) {
                "general", "engine", "lines", "bbr2", "bbr" -> {
                    val seen = mutableSetOf<String>()
                    for (i in s.body) {
                        val l = doc.lines[i]
                        if (ProfileDocument.trimmed(l).isEmpty() || ProfileDocument.isComment(l)) continue
                        val kv = ProfileDocument.keyValue(l)
                        if (kv == null) {
                            fail(i, "Expected  setting = value")
                            continue
                        }
                        val id = "$section.${kv.first}"
                        val key = ProfileKeys.byId[id]
                        if (key == null) {
                            warn(i, "Bondtun doesn't have a ${kv.first} setting in [${s.name}], so it's ignored.")
                            continue
                        }
                        val problem = key.problem(kv.second)
                        if (problem != null) {
                            fail(i, "$problem. Using the default instead.")
                            continue
                        }
                        key.unusual(kv.second)?.let { warn(i, "${kv.first}: $it") }
                        if (!seen.add(id)) warn(i, "${kv.first} is set twice; this later one is used.")
                        values[id] = kv.second
                    }
                }
                "rule" -> for (i in s.body) {
                    val l = doc.lines[i]
                    val t = ProfileDocument.trimmed(l)
                    if (t.isEmpty()) continue
                    val comment = ProfileDocument.isComment(l)
                    val body = if (comment) ProfileDocument.uncommented(l) else t
                    when (val r = ProfileLines.parseRule(body)) {
                        is ProfileLines.RuleResult.Ok -> rules += r.rule.copy(enabled = !comment)
                        is ProfileLines.RuleResult.Bad -> if (!comment) fail(i, r.message)
                        null -> if (!comment) fail(i, "Not a rule. Rules look like  DOMAIN-SUFFIX,chase.com,DIRECT")
                    }
                }
                "location" -> for (i in s.body) {
                    val l = doc.lines[i]
                    if (ProfileDocument.trimmed(l).isEmpty() || ProfileDocument.isComment(l)) continue
                    val eq = l.indexOf('=')
                    val name = if (eq > 0) ProfileDocument.trimmed(l.substring(0, eq)) else ""
                    val link = if (eq > 0) ProfileDocument.trimmed(l.substring(eq + 1)) else ""
                    if (name.isEmpty() || !link.startsWith("mqvpn://")) {
                        fail(i, "Not a server link. It should look like  Miami = mqvpn://1.2.3.4:443?key=…")
                        continue
                    }
                    if (locations.any { it.first == name }) {
                        warn(i, "There is already a location named $name; this one is skipped.")
                        continue
                    }
                    locations += name to link
                }
                else -> warn(s.header, "Bondtun doesn't use a [${s.name}] section, so it's ignored.")
            }
        }
        return Parsed(values, rules, locations, diags)
    }

    /** [text] with what changed between [old] and [new] written in. */
    fun write(new: Map<String, String>, old: Map<String, String>, text: String): String {
        val doc = ProfileDocument(text)
        for (key in ProfileKeys.all) {
            if (new[key.id] != old[key.id]) doc.set(key.section, key.name, new[key.id])
        }
        return doc.text
    }

    /**
     * Profiles saved by the capped-Wi-Fi builds (PR 82, now removed) say
     * wifi = auto or lane and have a capped-gateways line. Back to plain
     * wifi = on with no capped-gateways; every other line stays as it is.
     */
    fun dropCappedWifi(text: String): String {
        var section = ""
        val out = mutableListOf<String>()
        for (l in text.split("\n")) {
            ProfileDocument.headerName(l)?.let { section = it.lowercase() }
            if (section == "lines") {
                val t = l.trim()
                val kv = ProfileDocument.keyValue(l)
                if (kv != null && kv.first.lowercase() == "capped-gateways") continue
                if (t.startsWith("# Wi-Fi networks with a data cap")) continue
                if (t.startsWith("# Use this phone's Wi-Fi as a line. auto:")) {
                    out += l.substring(0, l.indexOf('#')) + "# " + WIFI_NOTE
                    continue
                }
                if (kv != null && kv.first.lowercase() == "wifi" && kv.second.trim().lowercase() in setOf("auto", "lane")) {
                    out += l.substring(0, l.indexOf(kv.first, ignoreCase = true).coerceAtLeast(0)) + "wifi = on"
                    continue
                }
            }
            out += l
        }
        return out.joinToString("\n")
    }

    private const val WIFI_NOTE =
        "Use this phone's Wi-Fi as a line. backup: with scheduler failover or backup-fec, it waits until the others fail."

    /** Sets one setting (null: back to its default) and returns the new text. */
    fun set(text: String, id: String, value: String?): String {
        val key = ProfileKeys.byId[id] ?: return text
        val doc = ProfileDocument(text)
        doc.set(key.section, key.name, value)
        return doc.text
    }

    // Pasted profiles

    /** Settings that belong to this phone, not to a profile copied from another device. */
    val deviceKeys: List<String> =
        ProfileKeys.keys("Lines").filter { it.onThisPhone }.map { it.id } + K.skipApps +
            K.autoReconnect + K.rescueUploads + K.thinConfirmations + K.autoSwitch // More → Switches

    /** This phone's choices that a pasted profile changes only when it sets them. */
    val keptUnlessSet: List<String> = listOf(K.mode, K.faxeMTU, K.holdLimit, K.memoryGuard, K.tunReader, K.threadPriority) +
        ProfileKeys.keys("BBR2").map { it.id } + ProfileKeys.keys("BBR").map { it.id }

    /**
     * A profile pasted from another device (the iPhone's, say) brings its
     * [General] and [Engine] settings and its rules, and keeps this phone's own
     * parts: its [Lines] settings (this phone's lines, sharing and name) and
     * its skip list. The team key is taken from the paste only when this phone
     * has none yet. Settings only the iPhone uses stay as pasted.
     */
    fun pasteKeepingLocal(remote: String, local: String): String {
        val r = parse(remote).values
        val l = parse(local).values
        val doc = ProfileDocument(remote)
        for (id in deviceKeys) {
            val key = ProfileKeys.byId[id] ?: continue
            val mine = l[id]
            if (id == K.teamKey && mine.isNullOrBlank() && !r[id].isNullOrBlank()) continue
            if (r[id] != mine) doc.set(key.section, key.name, mine)
        }
        // this phone's Bond Tun / Faxe Tun choice stays unless the pasted
        // profile sets it (as a profile from a link does on the iPhone)
        for (id in keptUnlessSet) {
            val key = ProfileKeys.byId[id] ?: continue
            val mine = l[id] ?: continue
            if (r[id] == null) doc.set(key.section, key.name, mine)
        }
        return doc.text
    }

    // The full default profile

    val ruleNotes = listOf(
        "# TYPE,VALUE,POLICY. Types: DOMAIN-SUFFIX (a site and its subdomains), DOMAIN, IP-CIDR, DST-PORT.",
        "# Policies: DIRECT (skips your server, uses this phone's own internet), REJECT (blocked),",
        "# BOOST (DST-PORT only: copied onto every line). Put # in front of a rule to switch it off.",
        "# On this phone only BOOST rules apply for now; DIRECT and REJECT rules are kept for the iPhone.",
    )
    val locationNotes = listOf(
        "# Name = mqvpn://… On this phone locations live in the Location tab; links in a pasted profile are added there.",
    )

    private fun example(key: ProfileKey): String = when (key.name) {
        "log-level" -> "info"
        "bbr2-fast-convergence", "bbr2-rttvar-compensation" -> "true"
        "reinjection" -> "off"
        "download-limit-mbps", "tun-mtu", "upload-limit-mbps", "follow-percent" -> "0"
        else -> key.protocolValue ?: ""
    }

    /** Every setting this phone uses, with its note; advanced ones are listed as notes until you set them. */
    fun template(): String {
        val out = mutableListOf(
            "# Bondtun profile",
            "# Change any value and save; changes apply on their own while connected.",
            "# Lines starting with # are notes. Delete a setting's line (or put # in front) to use its default.",
            "# The same format as the iPhone's: settings only the iPhone uses can stay in here, and this phone leaves them alone.",
            "",
        )
        for (section in ProfileKeys.sections) {
            out += "[$section]"
            for (key in ProfileKeys.onThisPhone(section)) {
                out += "# ${key.note}"
                out += if (key.advanced || key.defaultValue == null) {
                    "# ${key.name} = ${key.defaultValue ?: example(key)}"
                } else {
                    "${key.name} = ${key.defaultValue}"
                }
            }
            out += ""
        }
        out += "[Rule]"
        out += ruleNotes
        out += ""
        out += "[Location]"
        out += locationNotes
        out += ""
        return out.joinToString("\n")
    }

    /** A full profile with [values] set over the defaults. */
    fun render(values: Map<String, String>): String {
        val base = template()
        val start = parse(base).values
        val target = LinkedHashMap(start)
        target.putAll(values)
        return write(target, start, base)
    }

    /**
     * This phone's first profile: the setup it ran before profiles, written
     * out, so nothing changes until you change it. Where that setup differed
     * from the iPhone's defaults (3-second reconnects, always bbr2), the value
     * is written in.
     */
    fun firstProfile(
        wifi: Boolean,
        cellular: Boolean,
        shareWifi: Boolean,
        teamKey: String,
        deviceName: String,
        skipApps: List<String>,
    ): String {
        val v = linkedMapOf(
            K.reconnectInterval to "3",
            K.congestion to "bbr2",
            K.deviceName to deviceName.trim().ifEmpty { "S26" },
        )
        if (!wifi) v[K.wifi] = "off"
        if (!cellular) v[K.cellular] = "off"
        if (shareWifi) v[K.shareWifi] = "true"
        if (teamKey.isNotBlank()) v[K.teamKey] = teamKey.trim()
        if (skipApps.isNotEmpty()) v[K.skipApps] = skipApps.joinToString(", ")
        return render(v)
    }
}

/** A profile's settings with this phone's defaults filled in. */
/**
 * The website name the tunnel shows in its opening handshake (profile sni), so the carrier sees an
 * ordinary visit to that site. Only for a server link with the server's key ([serverPin]): the
 * phone then checks the server by that key, so any name works. Without one it would check the
 * server's certificate against this name and fail, so the server's address is used (null).
 */
fun tunnelSiteName(serverPin: String, profile: ProfileValues): String? {
    val n = profile.string(K.sni).lowercase()
    return n.takeIf { it.isNotEmpty() && serverPin.isNotBlank() && ProfileKey.isHostName(it) }
}

class ProfileValues(val values: Map<String, String>, val rules: List<Rule> = emptyList()) {
    fun isSet(id: String): Boolean = values.containsKey(id)

    /** The setting as text: the profile's value, else the default, else "". */
    fun string(id: String): String = (values[id] ?: ProfileKeys.byId[id]?.defaultValue ?: "").trim()

    fun bool(id: String): Boolean = ProfileKey.bool(string(id)) ?: false

    fun int(id: String): Int? = string(id).toIntOrNull()

    fun list(id: String): List<String> = ProfileKey.split(string(id))

    /** Ports of DST-PORT …,BOOST rules that are on. */
    val boostPorts: List<Int>
        get() = rules.filter { it.enabled && it.kind == RuleKind.PORT && it.action == RuleAction.BOOST }
            .mapNotNull { it.value.trim().toIntOrNull() }.distinct()

    companion object {
        fun of(text: String): ProfileValues = ProfileCodec.parse(text).let { ProfileValues(it.values, it.rules) }
    }
}

/**
 * What the tunnel gets from a profile, the same way the iPhone reads it
 * (Model.swift providerConfiguration): plain values, so the tests can check
 * them without Android.
 */
data class EngineSettings(
    val scheduler: String,
    val requestServerScheduler: Boolean,
    /** 0 bbr2, 1 bbr, 2 cubic, 3 none. */
    val congestion: Int,
    /** 0 debug … 3 error; null: the engine's default. */
    val logLevel: Int?,
    val reconnect: Boolean,
    val reconnectIntervalSec: Int,
    val dns: List<String>,
    val ipv6: Boolean,
    val reorderEnabled: Boolean,
    val reorderFiberLte: Boolean,
    val reorderPorts: List<Int>,
    /** 0: the reorder profile's own value. */
    val reorderMaxWaitMs: Int,
    val redundantEnabled: Boolean,
    /** Empty while redundant: all UDP. */
    val redundantPorts: List<Int>,
    val tcpLane: Boolean,
    /** 0 stream, 1 raw, 2 auto. */
    val tcpLaneMode: Int,
    val tcpLaneMaxFlows: Int,
    val tcpLaneIdleSec: Int,
    /** -1: the engine's default; 0 off, 1 deadline, 2 idle. */
    val reinjection: Int,
    /** Bytes per second; -1: not set, 0: no cap. */
    val recvRateLimit: Long,
    val multipath: Boolean,
    /** 0: the engine's default size. */
    val pathMtu: Int,
    val pmtud: Boolean,
    /** 0: automatic. */
    val tunMtu: Int,
    /** -1: the engine's default. */
    val bbr2FastConvergence: Int,
    val bbr2RttvarCompensation: Int,
    /** 0: built-in. */
    val uploadQueuePackets: Int,
    val uploadFairQueueBytes: Long,
    val wifi: Boolean,
    val wifiBackup: Boolean,
    val cellular: Boolean,
    val cellularBackup: Boolean,
    /** Faxe Tun's tunnel size; 0: Bond Tun. */
    val faxeMtu: Int,
    /** Upload packets the engine may hold, waiting or sent and not yet confirmed (engine-patches.sh). */
    val holdPackets: Int,
    /** Silence before the connection counts as dead (engine-patches.sh 11), ms; 0: the engine's own 120 s. */
    val deadAfterMs: Int,
    /** The line calls run on (engine-patches.sh 17): 0 the least delay, 1 own cellular, 2 own Wi-Fi, 3 borrowed, 4 off. */
    val callLine: Int,
    /** Uploads stuck on a line that can barely send go again on a better one (engine-patches.sh 16). */
    val rescueUploads: Boolean,
    /** Fewer download confirmations on the uplink (engine-patches.sh 19). */
    val thinConfirmations: Boolean,
    /** [BBR2] / [BBR] numbers set in the profile ("bbr2.loss-threshold" to 10.0); unset ones keep the protocol's. */
    val ccValues: Map<String, Double>,
    /** Upload cap, bits a second, every line together (engine-patches.sh section 6); 0 = none. */
    val uploadLimitBps: Long,
    /** Upload at this percent of what the server confirmed lately; 0 = off. */
    val followPercent: Int,
    val followWindowMs: Int,
    val followStartBps: Long,
    /** What goes out at once before the limits pace it. */
    val uploadBurstBytes: Int,
    /** The TUN read on the engine thread (tools/android/tun_reader.c); false: the SDK's reader. */
    val tunOnEngineThread: Boolean = true,
    /** The engine thread's priority as Linux nice, -20 to 19; null: as Android starts it. */
    val threadPriority: Int? = null,
) {
    companion object {
        /** One held packet: xquic's packet record (608 bytes) and its 1.4 KB buffer, as malloc rounds them up. */
        const val BYTES_PER_HELD_PACKET = 2200

        fun heldPackets(megabytes: Int): Int = clampInt(megabytes.toLong() * 1_048_576 / BYTES_PER_HELD_PACKET)

        /** A Long as an Int, stopping at the largest (or smallest) Int, so any number typed is safe to scale. */
        fun clampInt(v: Long): Int = v.coerceIn(Int.MIN_VALUE.toLong(), Int.MAX_VALUE.toLong()).toInt()

        /** n × m for a byte or bit rate; a negative n counts as 0. An Int times these never overflows a Long. */
        fun rate(n: Int, m: Long): Long = n.coerceAtLeast(0).toLong() * m

        /** Test mode: the profile's settings with the tried values over them; one the profile would refuse is left out. */
        fun live(profile: ProfileValues, tried: Map<String, String>): EngineSettings {
            val ok = tried.filter { (id, v) -> ProfileKeys.byId[id]?.problem(v) == null }
            return from(ProfileValues(profile.values + ok, profile.rules), relayed = false)
        }

        /** Only the numbers set (and valid); the 8 pacing gains go to the engine one by one. */
        fun ccValues(p: ProfileValues): Map<String, Double> {
            val out = LinkedHashMap<String, Double>()
            for ((section, algo) in listOf("BBR2" to "bbr2", "BBR" to "bbr")) {
                for (key in ProfileKeys.keys(section)) {
                    if (!p.isSet(key.id)) continue
                    val v = p.string(key.id)
                    if (key.problem(v) != null) continue
                    when (key.kind) {
                        Kind.Bool -> out["$algo.${key.name}"] = if (p.bool(key.id)) 1.0 else 0.0
                        is Kind.Decs -> ProfileKey.split(v).forEachIndexed { i, item ->
                            out["$algo.pacing-gain-${i + 1}"] = item.toDouble()
                        }
                        else -> v.toDoubleOrNull()?.let { out["$algo.${key.name}"] = it }
                    }
                }
            }
            return out
        }

        private const val MAX_COPY_PORTS = 16

        /** [relayed]: a country location reached through your server (the TCP lane stays off there). */
        fun from(p: ProfileValues, relayed: Boolean): EngineSettings {
            // copied onto every line: copy-to-every-line, BOOST rule ports, and DNS with dns-boost
            val copy = p.string(K.copyToEveryLine).lowercase()
            val allUdp = copy == "all-udp"
            val ports = mutableListOf<Int>()
            if (copy != "off" && !allUdp && copy.isNotEmpty()) ports += ProfileKey.split(copy).mapNotNull { it.toIntOrNull() }
            for (b in p.boostPorts) if (b !in ports) ports += b
            if (p.bool(K.dnsBoost) && 53 !in ports) ports += 53
            val redundant = allUdp || ports.isNotEmpty()

            val scheduler = p.string(K.scheduler).lowercase()
                .takeIf { it in listOf("wlb-udp-pin", "wlb", "minrtt", "failover", "backup-fec") } ?: "wlb-udp-pin"
            // Faxe Tun needs the TCP lane, so it turns the lane on; through your
            // server the lane stays off and Faxe Tun runs as Bond Tun
            val faxe = p.string(K.mode).lowercase() == "faxe-tun" && !relayed
            val lane = (p.bool(K.tcpLane) || faxe) && !relayed
            val limit = p.int(K.downloadLimit)?.let { rate(it, 125_000) }
            val reorderPorts = p.list(K.reorderPorts).mapNotNull { it.toIntOrNull() }
            val wifi = p.string(K.wifi).lowercase()
            val cellular = p.string(K.cellular).lowercase()
            fun optBool(id: String): Int = if (p.isSet(id)) (if (p.bool(id)) 1 else 0) else -1

            return EngineSettings(
                scheduler = scheduler,
                requestServerScheduler = p.bool(K.serverScheduler),
                congestion = mapOf("bbr2" to 0, "bbr" to 1, "cubic" to 2, "none" to 3)[p.string(K.congestion).lowercase()]
                    ?: if (redundant) 1 else 0,
                logLevel = mapOf("debug" to 0, "info" to 1, "warn" to 2, "error" to 3)[p.string(K.logLevel).lowercase()],
                reconnect = p.bool(K.autoReconnect),
                reconnectIntervalSec = p.int(K.reconnectInterval) ?: 5,
                dns = p.list(K.dnsServer).ifEmpty { listOf("1.1.1.1", "1.0.0.1") },
                ipv6 = p.bool(K.ipv6),
                reorderEnabled = p.bool(K.reorder) && reorderPorts.isNotEmpty(),
                reorderFiberLte = p.string(K.reorderProfile).lowercase() == "fiber-lte",
                reorderPorts = reorderPorts,
                reorderMaxWaitMs = p.int(K.reorderMaxWait) ?: 0,
                redundantEnabled = redundant,
                redundantPorts = if (allUdp) emptyList() else ports.take(MAX_COPY_PORTS),
                tcpLane = lane,
                // raw keeps TCP off the lane, which Faxe Tun can't do without: auto instead
                tcpLaneMode = (mapOf("stream" to 0, "raw" to 1)[p.string(K.tcpLaneMode).lowercase()] ?: 2)
                    .let { if (faxe && it == 1) 2 else it },
                // as typed (usually at most 64: the engine's lwIP pool is MEMP_NUM_TCP_PCB=128);
                // 0 or less leaves the engine's own
                tcpLaneMaxFlows = p.int(K.tcpLaneMaxFlows) ?: 64,
                tcpLaneIdleSec = p.int(K.tcpLaneIdle) ?: 300,
                reinjection = mapOf("off" to 0, "deadline" to 1, "idle" to 2)[p.string(K.reinjection).lowercase()] ?: -1,
                recvRateLimit = if (lane) (limit ?: 125_000_000L) else (limit ?: -1L),
                multipath = p.bool(K.multipath),
                // the engine kit refuses to start outside 1280-9000 (MqvpnTunnel's require) and the
                // engine refuses a tun-mtu outside it: past it, the engine's default (the note says so)
                pathMtu = p.int(K.pathMTU)?.takeIf { it in 1280..9000 } ?: 0,
                pmtud = p.bool(K.pmtud),
                tunMtu = p.int(K.tunMTU)?.takeIf { it in 1280..9000 } ?: 0,
                bbr2FastConvergence = optBool(K.bbr2FastConvergence),
                bbr2RttvarCompensation = optBool(K.bbr2RttvarCompensation),
                uploadQueuePackets = p.int(K.uploadQueue) ?: 0,
                uploadFairQueueBytes = rate(p.int(K.fairQueueKB) ?: 0, 1024),
                wifi = wifi != "off",
                wifiBackup = wifi == "backup",
                cellular = cellular != "off",
                cellularBackup = cellular == "backup",
                // as typed; the engine keeps Faxe Tun under its own largest
                faxeMtu = if (faxe) p.int(K.faxeMTU) ?: 9000 else 0,
                holdPackets = heldPackets(
                    p.int(K.holdLimit) ?: ProfileKeys.byId.getValue(K.holdLimit).defaultValue!!.toInt(),
                ),
                deadAfterMs = clampInt(rate(p.int(K.deadAfter) ?: 0, 1000)),
                callLine = listOf("auto", "cellular", "wifi", "borrowed", "off").indexOf(p.string(K.callLine)).let { if (it < 0) 1 else it },
                rescueUploads = p.bool(K.rescueUploads),
                thinConfirmations = p.bool(K.thinConfirmations),
                ccValues = ccValues(p),
                // as typed; 0 or less: off (the engine's own)
                uploadLimitBps = rate(p.int(K.uploadLimit) ?: 0, 1_000_000),
                followPercent = (p.int(K.followPercent) ?: 0).coerceAtLeast(0),
                followWindowMs = p.int(K.followWindow) ?: 1000,
                followStartBps = rate(p.int(K.followStart) ?: 10, 1_000_000),
                uploadBurstBytes = clampInt(rate(p.int(K.uploadBurst) ?: 64, 1024)),
                tunOnEngineThread = p.string(K.tunReader).lowercase() != "sdk",
                // as typed: Linux keeps nice within -20 to 19, and the log says if Android refuses it
                threadPriority = p.int(K.threadPriority),
            )
        }
    }
}
