// The voice-only line: on the capped AT&T Wi-Fi (wifi = lane, or auto on it)
// the Wi-Fi joins the tunnel carrying call copies only (engine-patches.sh 15),
// so calls get the box and bulk never does. The guard here is for a server
// older than the phone: such a server would still send downloads on the
// line. More than LIMIT_BYTES in a minute is no call, so the line comes off
// until Bondtun is turned off and on again, and the log says why.
package com.faxe.bondtun

object VoiceLine {
    /** A call with copies is well under 2 MB a minute; this is bulk. */
    const val LIMIT_BYTES = 30L * 1024 * 1024
    private const val WINDOW_MS = 60_000L

    @Volatile var tripped: Boolean = false
        private set

    private val window = ArrayDeque<Pair<Long, Long>>()

    /**
     * Once a second, with the voice-only line's total bytes (null: no such
     * line now). True when this call tripped the guard.
     */
    @Synchronized
    fun check(nowMs: Long, bytes: Long?): Boolean {
        if (tripped || bytes == null) {
            window.clear()
            return false
        }
        window.addLast(nowMs to bytes)
        while (window.size > 1 && nowMs - window.first().first > WINDOW_MS) window.removeFirst()
        if (bytes - window.first().second <= LIMIT_BYTES) return false
        tripped = true
        window.clear()
        return true
    }

    /** Turning Bondtun on again tries the line again. */
    @Synchronized
    fun reset() {
        tripped = false
        window.clear()
    }
}
