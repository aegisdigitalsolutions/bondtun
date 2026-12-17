package com.faxe.bondtun

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BorrowWireTest {
    @Test fun tokenIsTheLendersOwn() {
        // first 8 bytes of SHA-256("bondtun-relay|abc"), as core/lender.go LendToken and the iPhone compute it
        val want = intArrayOf(92, 19, 110, 122, 20, 242, 93, 31).map { it.toByte() }.toByteArray()
        assertArrayEquals(want, BorrowWire.token("abc"))
    }

    @Test fun probeIsZeroPVersionToken() {
        val t = BorrowWire.token("abc")
        val p = BorrowWire.probe(t)
        assertEquals(11, p.size)
        assertEquals(0.toByte(), p[0])
        assertEquals('P'.code.toByte(), p[1])
        assertEquals(1.toByte(), p[2])
        assertArrayEquals(t, p.copyOfRange(3, 11))
    }

    @Test fun offerGivesTheLinesAndTheName() {
        val name = "Jeff's iPhone".toByteArray()
        val buf = byteArrayOf(0, 'O'.code.toByte(), 1, 0b01, name.size.toByte()) + name
        val o = BorrowWire.offer(buf, buf.size)!!
        assertEquals(1, o.mask)
        assertEquals("Jeff's iPhone", o.name)
    }

    @Test fun anythingElseIsNoOffer() {
        assertNull(BorrowWire.offer(byteArrayOf(0, 'A'.code.toByte(), 1, 0, 1), 5))
        assertNull(BorrowWire.offer(byteArrayOf(0xB7.toByte(), 1, 2, 3, 4, 5), 6))
        assertNull(BorrowWire.offer(byteArrayOf(0, 'O'.code.toByte(), 1), 3))
    }

    @Test fun aNameLongerThanItsLengthByteIsCut() {
        val buf = byteArrayOf(0, 'O'.code.toByte(), 1, 1, 40, 'X'.code.toByte())
        assertEquals("X", BorrowWire.offer(buf, buf.size)!!.name)
    }

    @Test fun labelsFitTheEnginesFifteenBytes() {
        assertEquals("X1 cell", BorrowWire.label("X1", BorrowWire.UPLINK_CELL))
        assertEquals("Jeff's iPh cell", BorrowWire.label("Jeff's iPhone", BorrowWire.UPLINK_CELL))
        assertTrue(BorrowWire.label("Jeff’s iPhone 18 Pro", 0).toByteArray().size <= 15)
    }

    @Test fun aSmallSubnetIsSearchedWholeButNotThisPhone() {
        val me = BorrowWire.parseIp("192.168.1.70")!!
        val t = BorrowWire.targets(me, 24)
        assertEquals(253, t.size)
        assertEquals("192.168.1.1", BorrowWire.ipString(t.first()))
        assertEquals("192.168.1.254", BorrowWire.ipString(t.last()))
        assertTrue(me !in t)
    }

    @Test fun aBigNetworkOnlyTriesTheRouter() {
        val me = BorrowWire.parseIp("10.20.30.40")!!
        assertEquals(listOf("10.20.0.1"), BorrowWire.targets(me, 16).map { BorrowWire.ipString(it) })
    }

    @Test fun eachLendersCellularOnceAndNeverOurOwn() {
        val me = BorrowWire.parseIp("192.168.1.70")!!
        val seen = listOf(
            BorrowWire.Seen(BorrowWire.parseIp("192.168.1.80")!!, "iPhone", 0b11),
            BorrowWire.Seen(BorrowWire.parseIp("192.168.1.81")!!, "iPhone", 0b01), // same phone, 2nd address
            BorrowWire.Seen(BorrowWire.parseIp("192.168.1.90")!!, "X1", 0b01),
            BorrowWire.Seen(BorrowWire.parseIp("192.168.1.95")!!, "Pad", 0b10),    // Wi-Fi only: nothing
            BorrowWire.Seen(me, "S26", 0b01),                                      // ourselves
        )
        assertEquals(
            listOf("iPhone cell" to "192.168.1.80", "X1 cell" to "192.168.1.90"),
            BorrowWire.cellLines(seen, me),
        )
    }

    @Test fun addressesRoundTrip() {
        assertEquals("64.177.49.68", BorrowWire.ipString(BorrowWire.parseIp("64.177.49.68")!!))
        assertNull(BorrowWire.parseIp("300.1.1.1"))
        assertNull(BorrowWire.parseIp("fe80::1"))
    }
}
