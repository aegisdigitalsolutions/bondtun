// Bluetooth internet: only while every other line is dead (tools/android/StandbyLine.kt).
// The iPhone's ios/Tests/main.swift checks the same.
package com.faxe.bondtun

import com.mqvpn.sdk.core.standby.StandbyLine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StandbyLineTest {
    private val s = StandbyLine()
    private var now = 0L
    private var tx = 0L
    private var rx = 0L

    private fun run(seconds: Int, send: Boolean, answer: Boolean, closed: Boolean = false): List<Long> =
        (1..seconds).flatMap {
            now += 1000
            if (send) tx += 100
            if (answer) rx += 100
            s.look(now, listOf(StandbyLine.Line(1, tx, rx, closed)))
        }

    @Test
    fun aLineThatWorksOrIsQuietOrSlowKeepsBluetoothOut() {
        run(60, send = true, answer = true)
        assertFalse(s.on)
        run(60, send = false, answer = false)
        assertFalse("quiet", s.on)
        run(4, send = true, answer = false)
        run(3, send = true, answer = true)
        assertFalse("slow", s.on)
    }

    @Test
    fun aDeadLineBringsItInAndOneThatIsBackSendsItAway() {
        run(10, send = true, answer = true)
        run(5, send = true, answer = false)
        assertFalse("not yet", s.on)
        run(1, send = true, answer = false)
        assertTrue(s.on)
        run(60, send = true, answer = false)
        assertTrue("still dead", s.on)
        run(5, send = true, answer = true)
        assertTrue("back for 4 s", s.on)
        run(1, send = true, answer = true)
        assertFalse("back for 5 s", s.on)
        // again within a minute: it stays twice as long
        run(6, send = true, answer = false)
        assertTrue(s.on)
        run(10, send = true, answer = true)
        assertTrue(s.on)
        run(1, send = true, answer = true)
        assertFalse(s.on)
    }

    @Test
    fun sleepingSaysNothingAboutTheLine() {
        run(10, send = true, answer = true)
        run(3, send = true, answer = false)
        now += 60_000
        run(4, send = true, answer = false)
        assertFalse(s.on)
    }

    @Test
    fun oneLineThatAnswersIsEnough() {
        for (t in 1L..20L) s.look(t * 1000, listOf(StandbyLine.Line(1, t * 100, 0), StandbyLine.Line(2, t, t)))
        assertFalse(s.on)
    }

    @Test
    fun noLineAtAllBringsItInAfterTwoSeconds() {
        s.look(1000, emptyList())
        s.look(2000, emptyList())
        assertFalse(s.on)
        s.look(3000, emptyList())
        assertTrue(s.on)
    }

    @Test
    fun aLineTheEngineGaveUpOnIsOpenedAgain() {
        assertTrue(run(20, send = true, answer = false).isEmpty())
        assertTrue(s.on)
        assertEquals(listOf(1L, 1L), run(60, send = false, answer = false, closed = true))
        assertTrue(s.on)
    }
}
