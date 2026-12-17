package com.faxe.bondtun

import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceLineTest {
    @After fun clear() = VoiceLine.reset()

    @Test
    fun aCallNeverTripsIt() {
        VoiceLine.reset()
        var bytes = 0L
        for (s in 0 until 600) {
            bytes += 40_000 // ~320 kbit/s: a call with copies, generously
            assertFalse(VoiceLine.check(s * 1000L, bytes))
        }
        assertFalse(VoiceLine.tripped)
    }

    @Test
    fun bulkTripsItUntilReset() {
        VoiceLine.reset()
        var bytes = 0L
        var tripped = false
        for (s in 0 until 60) {
            bytes += 5L * 1024 * 1024 // 40 Mbit/s of download
            if (VoiceLine.check(s * 1000L, bytes)) { tripped = true; break }
        }
        assertTrue(tripped && VoiceLine.tripped)
        assertFalse(VoiceLine.check(70_000L, bytes + 1))
        VoiceLine.reset()
        assertFalse(VoiceLine.tripped)
    }

    @Test
    fun noLineMeansNothingToCount() {
        VoiceLine.reset()
        assertFalse(VoiceLine.check(0, null))
        assertFalse(VoiceLine.check(1000, 0))
        assertFalse(VoiceLine.check(2000, VoiceLine.LIMIT_BYTES))
    }
}
