package com.faxe.bondtun

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AwareTestTest {
    /** The iPhone writes the same JSON (AwarePing in AwareReport.swift). */
    @Test
    fun readsTheIphonesDatagram() {
        val b = """{"reply":true,"n":7}""".toByteArray()
        assertEquals(AwarePing(7, reply = true), AwarePing.decode(b, b.size))
        val mine = AwarePing(3, reply = false).encode()
        assertEquals("""{"n":3,"reply":false}""", String(mine))
        assertNull(AwarePing.decode("junk".toByteArray(), 4))
    }

    @Test
    fun saysWhatStandsInTheWay() {
        val able = AwareAbility(hardware = true, availableNow = true, pairing = true, links = 8)
        assertTrue(able.verdict.startsWith("Able to pair."))
        assertTrue(able.copy(hardware = false).verdict.contains("no Wi-Fi Aware"))
        assertTrue(able.copy(pairing = false).verdict.contains("not the pairing"))
        assertTrue(able.copy(availableNow = false).verdict.contains("off right now"))
    }
}
