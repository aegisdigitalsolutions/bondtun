package com.faxe.bondtun

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class HelloRoundTest {
    private class Script(val results: List<Result<String>>) {
        var calls = 0
        val pauses = mutableListOf<Long>()
        suspend fun attempt(): Result<String> = results[calls++]
        suspend fun pause(ms: Long) { pauses += ms }
    }

    private val lost = Result.failure<String>(java.net.SocketTimeoutException("connect timed out"))

    @Test fun anAnswerFirstTimeIsTheRound() = runBlocking {
        val s = Script(listOf(Result.success("200")))
        val r = helloRound(pause = s::pause, attempt = s::attempt)
        assertEquals("200", r.getOrNull())
        assertEquals(1, s.calls)
        assertEquals(emptyList<Long>(), s.pauses)
    }

    @Test fun aLostConnectionIsTriedAgainAfterAShortGap() = runBlocking {
        val s = Script(listOf(lost, lost, Result.success("200")))
        val r = helloRound(pause = s::pause, attempt = s::attempt)
        assertEquals("200", r.getOrNull())
        assertEquals(3, s.calls)
        assertEquals(listOf(HELLO_GAP_MS, HELLO_GAP_MS), s.pauses)
    }

    @Test fun threeLostTriesAreAMiss() = runBlocking {
        val s = Script(listOf(lost, lost, lost, Result.success("never asked")))
        val r = helloRound(pause = s::pause, attempt = s::attempt)
        assertTrue(r.isFailure)
        assertEquals(HELLO_TRIES, s.calls)
    }

    @Test fun theRoundFitsInsideTheServersOnlineWindow() {
        // tools/bondtun-agent.py ONLINE_S = 45: a device is listed online
        // while its last hello is under 45 s old. One whole round of lost
        // tries (each up to a 5 s connect) plus the gaps, then the next round,
        // must still land inside it.
        val worstRoundMs = HELLO_TRIES * HELLO_CONNECT_MS + (HELLO_TRIES - 1) * HELLO_GAP_MS
        assertTrue(worstRoundMs + HELLO_EVERY_MS < 45_000)
    }

    @Test fun theNextRoundKeepsTheRhythm() {
        assertEquals(HELLO_EVERY_MS - 4_000, helloWait(elapsedMs = 4_000))
        assertEquals(0L, helloWait(elapsedMs = HELLO_EVERY_MS + 3_000))
    }
}
