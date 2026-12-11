// One hello round of the super network (SuperNetwork.kt). The hello is one
// small TCP connection through the tunnel; a burst of loss on the lines can
// cost it, and three missed rounds (the server's 45 s, ONLINE_S in
// tools/bondtun-agent.py) take this phone off your network, so the iPhones
// stop asking it for lines. A try that doesn't reach the agent is tried again
// a moment later, up to HELLO_TRIES times; any answer from the server, good or
// bad, ends the round. Rounds start every HELLO_EVERY_MS, counted from the
// start of the last one, so a slow round doesn't push the next one late.
package com.faxe.bondtun

const val HELLO_EVERY_MS = 15_000L
const val HELLO_TRIES = 3
const val HELLO_GAP_MS = 2_000L
/** How long one try waits to connect (and then for the answer). */
const val HELLO_CONNECT_MS = 5_000L

/** Runs [attempt] until it succeeds or [tries] are used, [gapMs] apart. */
suspend fun <T> helloRound(
    tries: Int = HELLO_TRIES,
    gapMs: Long = HELLO_GAP_MS,
    pause: suspend (Long) -> Unit,
    attempt: suspend () -> Result<T>,
): Result<T> {
    var result = attempt()
    var used = 1
    while (result.isFailure && used < tries) {
        pause(gapMs)
        result = attempt()
        used++
    }
    return result
}

/** How long to wait before the next round, after one that took [elapsedMs]. */
fun helloWait(elapsedMs: Long): Long = (HELLO_EVERY_MS - elapsedMs).coerceAtLeast(0)
