// A line the engine gave up on is opened again (tools/android/LineRenewal.kt).
// The iPhone's ios/Tests/main.swift checks the same.
package com.faxe.bondtun

import com.mqvpn.sdk.core.bluetooth.LineRenewal
import org.junit.Assert.assertEquals
import org.junit.Test

class LineRenewalTest {
    @Test
    fun aClosedLineIsOpenedAgainEvery30Seconds() {
        val r = LineRenewal()
        val opened = (0L..90L step 5).filter { r.look(it * 1000, listOf(7)).isNotEmpty() }
        assertEquals(listOf(30L, 60L, 90L), opened)
    }

    @Test
    fun aLineThatIsBackStartsOver() {
        val r = LineRenewal()
        r.look(0, listOf(7, 8))
        r.look(20_000, listOf(8))
        assertEquals(listOf(8L), r.look(30_000, listOf(7, 8)))
        assertEquals(listOf(7L), r.look(60_000 - 1, listOf(7, 8)) + r.look(60_000, listOf(7)))
    }
}
