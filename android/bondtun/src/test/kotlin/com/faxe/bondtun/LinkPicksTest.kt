// Links switched on and off by hand (tools/android/LinkPicks.kt).
package com.faxe.bondtun

import com.mqvpn.sdk.core.borrow.BorrowPolicy
import com.mqvpn.sdk.core.borrow.LinkKind
import com.mqvpn.sdk.core.borrow.LinkPicks
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkPicksTest {
    @Test
    fun bluetoothWaitsForItsSwitch() {
        val p = LinkPicks()
        assertTrue(p.uses("iPhone", LinkKind.WIFI))
        assertTrue(p.uses("iPhone", LinkKind.HOTSPOT))
        assertFalse(p.uses("iPhone", LinkKind.BLUETOOTH))
        assertFalse(p.uses("iPhone", LinkKind.CABLE))
        assertTrue(p.with("iPhone", LinkKind.BLUETOOTH, true).uses("iPhone", LinkKind.BLUETOOTH))
    }

    @Test
    fun eachLinkHasItsOwnSwitch() {
        val p = LinkPicks().with("AT&T | iPhone", LinkKind.WIFI, false)
        assertFalse(p.uses("AT&T | iPhone", LinkKind.WIFI))
        assertTrue(p.uses("AT&T | iPhone", LinkKind.HOTSPOT))
        assertTrue(p.uses("iPad", LinkKind.WIFI))
        assertEquals(listOf("AT&T | iPhone" to LinkKind.WIFI), p.chosen)
        assertEquals(LinkPicks(), p.without("AT&T | iPhone", LinkKind.WIFI))
    }

    @Test
    fun byHandUsesOnlyWhatWasSwitchedOn() {
        val p = LinkPicks(auto = false).with("iPhone", LinkKind.HOTSPOT, true)
        assertTrue(p.uses("iPhone", LinkKind.HOTSPOT))
        assertFalse(p.uses("iPhone", LinkKind.WIFI))
        assertFalse(p.uses("iPad", LinkKind.HOTSPOT))
    }

    @Test
    fun tellsTheLinksApart() {
        val wifi = setOf("wlan0")
        assertEquals(LinkKind.WIFI, LinkKind.of("wlan0", wifi))
        assertEquals(LinkKind.HOTSPOT, LinkKind.of("swlan0", wifi))
        assertEquals(LinkKind.HOTSPOT, LinkKind.of("wlan0", emptySet()))
        assertEquals(LinkKind.BLUETOOTH, LinkKind.of("bt-pan", wifi))
        assertEquals(LinkKind.CABLE, LinkKind.of("rndis0", wifi))
        assertEquals(LinkKind.CABLE, LinkKind.of("eth0", wifi))
    }

    @Test
    fun aSwitchAsksAgainAtOnceEvenARestingDevice() {
        val p = BorrowPolicy(1000, 0)
        assertTrue(p.probeDue(30_000))
        p.rest("192.168.43.20", 30_000)
        assertNull(p.offer("192.168.43.20", "iPhone", 1, 31_000))
        assertFalse(p.probeDue(31_000))
        p.askAgain()
        assertTrue(p.probeDue(31_000))
        assertEquals("iPhone cell", p.offer("192.168.43.20", "iPhone", 1, 31_000))
    }

    @Test
    fun aDeviceOnThisPhonesBluetoothMovesToItsHotspot() {
        val p = BorrowPolicy(1000, 0)
        val bluetooth = BorrowPolicy.key("192.168.44.20", 0)
        p.added(bluetooth, p.offer(bluetooth, "iPhone", 1, 0)!!, 0)
        assertNull(p.replaces("192.168.43.20", "iPhone", 1, 1000))
        assertEquals(bluetooth, p.replaces("192.168.43.20", "iPhone", 1, 11_000))
    }
}
