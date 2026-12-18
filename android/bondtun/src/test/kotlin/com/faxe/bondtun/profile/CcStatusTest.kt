package com.faxe.bondtun.profile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CcStatusTest {
    private val live = CcStatus.Live(
        sent = "bbr.cwnd-gain=5;bbr.pacing-gain-1=1.4;bbr2.drain-gain=0.5;",
        server = "used=2;refused=bbr2.drain-gain:impossible",
        refusedHere = emptyList(),
    )

    @Test
    fun saysWhatTheServerDid() {
        assertNull(CcStatus.line("bbr.cwnd-gain", null, true))
        assertEquals(CcStatus.Tone.OK, CcStatus.line("bbr.cwnd-gain", live, true)?.second)
        assertEquals(CcStatus.Tone.OK, CcStatus.line("bbr.pacing-gains", live, true)?.second)
        assertEquals(CcStatus.Tone.BAD, CcStatus.line("bbr2.drain-gain", live, true)?.second)
        assertNull(CcStatus.line("bbr.startup-gain", live, true))
        assertEquals(CcStatus.Tone.OK, CcStatus.line("bbr.cwnd-gain", live, false)?.second)
        assertEquals(CcStatus.Tone.WARN, CcStatus.line("bbr.cwnd-gain", live.copy(server = null), true)?.second)
        assertEquals(CcStatus.Tone.BAD, CcStatus.line("bbr.cwnd-gain", live.copy(refusedHere = listOf("bbr.cwnd-gain")), true)?.second)
        assertEquals("not-allowed", CcStatus.refused("used=0;refused=all:not-allowed")["all"])
    }
}
