// Bondtun (tools/android-patches.sh 10, copied into the engine's SDK).
package com.mqvpn.sdk.core.standby

/**
 * When Bluetooth internet may carry the tunnel (profile: [Lines] bluetooth =
 * backup). It is slow, and usually another phone's cellular that Wi-Fi reaches
 * faster, so it is never bonded next to a line that works. It joins only once
 * every other line is dead, and leaves again once one of them is back.
 *
 * Dead: there is no other line for 2 s, or this phone has been sending on them
 * for 5 s and not one byte came back on any. A quiet line is not a dead one
 * (nothing was sent, so nothing is owed), and neither is a slow one.
 *
 * [BluetoothBackup] asks once a second. The same rules as the iPhone's
 * ios/Shared/StandbyLine.swift. Times are milliseconds on one clock that never
 * goes back. One thread.
 */
class StandbyLine {
    /** Another line of this phone, as the engine lists it. [closed]: the engine gave up on it. */
    data class Line(val id: Long, val tx: Long, val rx: Long, val closed: Boolean = false)

    /** The standby line should be up. */
    var on = false
        private set

    private var seen = emptyMap<Long, Line>()
    private var lookedAt: Long? = null
    private var emptySince: Long? = null
    private var unansweredSince: Long? = null
    private var backSince: Long? = null
    private var stay = BACK_MS
    private var leftAt: Long? = null
    private var renewedAt = 0L

    /**
     * One look at the other lines at [now]. Returns the lines to open again:
     * the engine stops trying a dead line after a few minutes, and with the
     * standby keeping the tunnel up it would never come back.
     */
    fun look(now: Long, all: List<Line>): List<Long> {
        val lines = all.filter { !it.closed }
        val sent = lines.any { it.tx > (seen[it.id]?.tx ?: 0) }
        val heard = lines.any { it.rx > (seen[it.id]?.rx ?: 0) }
        seen = lines.associateBy { it.id }
        if (since(lookedAt, now) >= SLEPT_MS) {
            emptySince = null
            unansweredSince = null
            backSince = null
        }
        lookedAt = now

        emptySince = if (lines.isEmpty()) emptySince ?: now else null
        if (heard) unansweredSince = null else if (sent && unansweredSince == null) unansweredSince = now
        val dead = since(emptySince, now) >= NO_LINE_MS || since(unansweredSince, now) >= SILENT_MS

        if (!on) {
            if (!dead) return emptyList()
            on = true
            backSince = null
            renewedAt = now
            val again = leftAt != null && since(leftAt, now) < AGAIN_MS
            stay = if (again) minOf(stay * 2, LONGEST_BACK_MS) else BACK_MS
            return emptyList()
        }
        if (dead || lines.isEmpty()) backSince = null else if (heard && backSince == null) backSince = now
        if (since(backSince, now) >= stay) {
            on = false
            leftAt = now
            return emptyList()
        }
        val closed = all.filter { it.closed }.map { it.id }
        if (closed.isEmpty() || now - renewedAt < RENEW_MS) return emptyList()
        renewedAt = now
        return closed
    }

    private fun since(t: Long?, now: Long): Long = if (t == null) -1 else now - t

    companion object {
        const val NO_LINE_MS = 2000L
        const val SILENT_MS = 5000L
        /** How long the others must be back before the standby leaves: the only time both carry traffic, so it is short. */
        const val BACK_MS = 5000L
        /** Needed again within a minute of leaving, it stays twice as long. */
        const val LONGEST_BACK_MS = 20_000L
        const val AGAIN_MS = 60_000L
        /** A gap this long between two looks: the phone slept, so its silence says nothing about the lines. */
        const val SLEPT_MS = 4000L
        const val RENEW_MS = 30_000L
    }
}
