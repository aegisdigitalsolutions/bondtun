// Bondtun (tools/android-patches.sh 9, copied into the engine's SDK).
package com.mqvpn.sdk.core.borrow

import java.security.MessageDigest

/** A borrowed line as it is now, for [BorrowPolicy.check]. */
data class LineHealth(
    /** The lender's last answer (relay/bt_relay.h): 1 forwarding, 0 its line is down, 2 other team key, -1 none yet. */
    val lastStatus: Int,
    /** Since the lender last said it is forwarding; -1: never. */
    val ackedAgoMs: Long,
    /** How long this phone has refused every send on the line; 0: none. */
    val refusedMs: Int,
    /** The line's delay; 0: not measured yet. */
    val srttMs: Int,
    /** The smallest delay among the other lines carrying traffic; null: none. */
    val bestOtherMs: Int?,
)

/**
 * When to look for sharing devices, which lines to borrow, and when to drop
 * one, kept apart from the sockets so it can be tested
 * (android/bondtun BorrowPolicyTest). The same rules as the iPhone's
 * RelayManager.swift and LagBench.swift, with two differences: only a
 * device's cellular is borrowed (its Wi-Fi, on this phone's hotspot, is this
 * phone's own line coming back), and a lender that falls silent is dropped
 * after 8 seconds instead of 15, because an iPhone leaves the hotspot more
 * often than the S26 leaves an iPhone.
 *
 * A lender goes by its [key]: its address, and the link when it is Bluetooth or
 * a cable, since every iPhone's hotspot is 172.20.10.1.
 *
 * Times are milliseconds on one clock that never goes back. One thread.
 */
class BorrowPolicy(private val lagLimitMs: Int, private val startedMs: Long) {
    private class Line(val label: String, val addedMs: Long) {
        var laggySince: Long? = null
    }

    private class Bench(val untilMs: Long, val waitMs: Long)

    private val lines = HashMap<String, Line>()
    private val cooldown = HashMap<String, Long>()
    /** By label: a laggy line is laggy over every link. Kept after a line is gone, so one that keeps going bad stays out longer each time. */
    private val benches = HashMap<String, Bench>()
    private var probedMs: Long? = null
    /** Since when a device borrowed over Bluetooth or a cable has also answered elsewhere, by label. */
    private val betterSince = HashMap<String, Long>()

    /** Ask the sharing devices now? Every 2 s for the first 20 s, then every 10 s. */
    fun probeDue(now: Long): Boolean {
        val every = if (now - startedMs < 20_000) 2000 else 10_000
        val last = probedMs
        if (last != null && now - last < every) return false
        probedMs = now
        return true
    }

    /**
     * The device at [key] offers its lines ([uplinks]: 1 cellular, 2
     * Wi-Fi): the name for a new line to it, or null when there is none to add.
     */
    fun offer(key: String, name: String, uplinks: Int, now: Long): String? {
        if (uplinks and CELLULAR == 0 || key in lines) return null
        if (now < (cooldown[key] ?: 0)) return null
        val label = label(name, key.substringBefore('%'))
        if (now < (benches[label]?.untilMs ?: 0)) return null
        // one device answering at two addresses is one line, not two
        return label.takeIf { l -> lines.values.none { it.label == l } }
    }

    /**
     * The line to drop first, because its device now also answers at [key], on
     * this phone's Wi-Fi or hotspot, which beats Bluetooth; or null. It has to
     * have answered there for 10 seconds, so a line never follows a link that
     * comes and goes.
     */
    fun replaces(key: String, name: String, uplinks: Int, now: Long): String? {
        if (ownLink(key) || uplinks and CELLULAR == 0 || now < (cooldown[key] ?: 0)) return null
        val label = label(name, key)
        val old = lines.entries.firstOrNull { it.value.label == label && ownLink(it.key) }?.key ?: return null
        val since = betterSince.getOrPut(label) { now }
        if (now - since > BETTER_GONE_MS) {
            betterSince[label] = now // that was another time
            return null
        }
        return old.takeIf { now - since >= SETTLED_MS }
    }

    fun added(key: String, label: String, now: Long) {
        lines[key] = Line(label, now)
        betterSince.remove(label)
    }

    /** Asks again at once: the device may still be there on another link. */
    fun removed(key: String) {
        lines.remove(key)
        probedMs = null
    }

    /** A link was switched on or off by hand: ask everyone again now, the ones resting too. */
    fun askAgain() {
        cooldown.clear()
        probedMs = null
    }

    /** Leave this device alone for a while (its line could not be added, say). */
    fun rest(key: String, now: Long) {
        cooldown[key] = now + REST_MS
    }

    /** Once a second per line: why it has to go now (it then rests for a while), or null. */
    fun check(key: String, now: Long, h: LineHealth): String? {
        val line = lines[key] ?: return null
        val age = now - line.addedMs
        val silent = if (h.ackedAgoMs < 0) age else minOf(age, h.ackedAgoMs)
        val why = when {
            h.lastStatus == STATUS_BAD_TOKEN -> "its team key is a different one"
            h.lastStatus == STATUS_DOWN -> "its cellular is not connected"
            silent > SILENT_MS -> "no answer from it"
            h.refusedMs >= REFUSED_MS -> "this phone refuses to send to it"
            else -> null
        }
        if (why != null) {
            rest(key, now)
            return why
        }
        if (age < WARMUP_MS || !laggy(h)) {
            line.laggySince = null
            return null
        }
        val since = line.laggySince ?: now.also { line.laggySince = it }
        if (now - since < SUSTAIN_MS) return null
        val last = benches[line.label]
        val wait = if (last != null && now < last.untilMs + BENCH_LONGEST_MS) {
            minOf(last.waitMs * 2, BENCH_LONGEST_MS)
        } else {
            BENCH_FIRST_MS
        }
        benches[line.label] = Bench(now + wait, wait)
        return "laggy, ${h.srttMs} ms against ${h.bestOtherMs} ms; back in ${wait / 1000} s"
    }

    private fun laggy(h: LineHealth): Boolean {
        val best = h.bestOtherMs ?: return false
        return lagLimitMs > 0 && h.srttMs >= lagLimitMs && best in 1 until lagLimitMs && h.srttMs >= best.toLong() * 3
    }

    companion object {
        /** A lender's [address], and the link when it is Bluetooth or a cable (0: one this phone shares itself). */
        fun key(address: String, link: Long?): String = if (link == null) address else "$address%$link"

        /**
         * Whether the other end of [link] (Bluetooth internet) is a device whose
         * cellular is borrowed already, over whichever link: both would be one
         * SIM. [seen]: the devices that answered, by key; [answering]: the names
         * of the borrowed lines that work.
         */
        fun covers(link: Long, seen: Map<String, String>, answering: Set<String>): Boolean =
            seen.any { (key, device) -> key.endsWith("%$link") && label(device, key.substringBefore('%')) in answering }

        private fun ownLink(key: String) = '%' in key

        const val CELLULAR = 1
        /** In a lender's offer: it was told not to lend to this phone (BT_OFFER_NOT_YOU). */
        const val NOT_YOU = 0x80
        private const val STATUS_DOWN = 0
        private const val STATUS_BAD_TOKEN = 2
        private const val SILENT_MS = 8000L
        private const val REFUSED_MS = 1000
        private const val SETTLED_MS = 10_000L
        private const val BETTER_GONE_MS = 25_000L
        private const val REST_MS = 20_000L
        private const val WARMUP_MS = 5000L
        private const val SUSTAIN_MS = 5000L
        private const val BENCH_FIRST_MS = 30_000L
        private const val BENCH_LONGEST_MS = 300_000L
        private const val SUFFIX = " cell"
        /** The engine's line names hold 15 bytes. */
        private const val NAME_BYTES = 15

        /** "iPhone cell", cut to what the engine's line names hold; the address when the device has no name. */
        fun label(name: String, address: String): String {
            val base = StringBuilder()
            var bytes = SUFFIX.length
            for (c in name.trim().ifEmpty { address }.codePoints()) {
                val s = String(Character.toChars(c))
                bytes += s.toByteArray().size
                if (bytes > NAME_BYTES) break
                base.append(s)
            }
            return base.append(SUFFIX).toString()
        }

        /** Is this the name of a borrowed line ([label])? This phone's own are named "cellular-123". */
        fun isBorrowed(line: String): Boolean = line.endsWith(SUFFIX)

        /** Which of these addresses to ask: local IPv4 ones, once each, and never this phone itself. */
        fun targets(addresses: List<String>, own: Set<String>): List<String> =
            addresses.map { it.trim() }.filter { it !in own && isLocal(it) }.distinct()

        private fun isLocal(ip: String): Boolean {
            val b = bytes(ip)?.map { it.toInt() and 255 } ?: return false
            return b[0] == 10 || (b[0] == 172 && b[1] in 16..31) || (b[0] == 192 && b[1] == 168) ||
                (b[0] == 169 && b[1] == 254)
        }

        /** "192.168.43.20" as four bytes; null when it is anything else. */
        fun bytes(ip: String): ByteArray? {
            val parts = ip.split('.')
            if (parts.size != 4) return null
            return ByteArray(4) { i ->
                val p = parts[i]
                if (p.isEmpty() || p.length > 3 || !p.all { it in '0'..'9' } || p.toInt() > 255) return null
                p.toInt().toByte()
            }
        }

        /** What the lender checks the team key with (relay/bt_relay.h); null without a team key. */
        fun token(teamKey: String): ByteArray? {
            val key = teamKey.trim().ifEmpty { return null }
            return MessageDigest.getInstance("SHA-256").digest("bondtun-relay|$key".toByteArray()).copyOf(8)
        }
    }
}
