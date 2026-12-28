// Links switched on and off by hand (tools/android/LinkPicks.kt).
package com.faxe.bondtun

import com.faxe.bondtun.profile.ProfileValues
import com.mqvpn.sdk.core.borrow.BorrowPolicy
import com.mqvpn.sdk.core.borrow.LineRole
import com.mqvpn.sdk.core.borrow.LinkKind
import com.mqvpn.sdk.core.borrow.LinkPicks
import com.mqvpn.sdk.core.model.MqvpnConfig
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

    @Test
    fun aMainLineAndItsBackup() {
        val iphone = LinkPicks.device("iPhone")
        val ipad = LinkPicks.device("iPad")
        assertEquals(LineRole.TOGETHER, LinkPicks().role(LinkPicks.WIFI))
        val any = LinkPicks(main = LinkPicks.WIFI)
        assertEquals(LineRole.MAIN, any.role(LinkPicks.WIFI))
        assertEquals(LineRole.BACKUP, any.role(LinkPicks.CELLULAR))
        assertEquals(LineRole.BACKUP, any.role(iphone))
        val one = any.copy(backup = iphone)
        assertEquals(LineRole.BACKUP, one.role(iphone))
        assertEquals(LineRole.OFF, one.role(LinkPicks.CELLULAR))
        assertEquals(LineRole.OFF, one.role(ipad))
        // this phone's own lines stand by behind two devices
        assertEquals(LineRole.BACKUP, LinkPicks(main = iphone, backup = ipad).role(LinkPicks.CELLULAR))
        assertEquals("iPhone", LinkPicks.deviceOf(iphone))
    }

    @Test
    fun theTunnelRunsTheMainLine() {
        val exit = Exit(name = "Home", host = "192.0.2.1", port = 443, key = "k")
        val wifiOff = ProfileValues.of("[Lines]\nwifi = off\n")
        val c = engineConfig(exit, wifiOff, LinkPicks(main = LinkPicks.CELLULAR, backup = LinkPicks.WIFI))
        assertEquals(MqvpnConfig.Scheduler.FAILOVER, c.scheduler)
        assertTrue(c.cellularPathEnabled && !c.cellularPathBackup)
        assertTrue(c.wifiPathEnabled && c.wifiPathBackup)
        val together = engineConfig(exit, wifiOff)
        assertEquals(MqvpnConfig.Scheduler.WLB_UDP_PIN, together.scheduler)
        assertFalse(together.wifiPathEnabled)
    }

    @Test
    fun bluetoothInternetStaysOutOfAPickedPair() {
        val exit = Exit(name = "Home", host = "192.0.2.1", port = 443, key = "k")
        fun bluetooth(picks: LinkPicks) = engineConfig(exit, ProfileValues.of(""), picks)
        assertTrue(bluetooth(LinkPicks()).let { it.bluetoothPathEnabled && it.bluetoothPathBackup })
        assertTrue(bluetooth(LinkPicks(main = LinkPicks.CELLULAR)).bluetoothPathEnabled) // every other line stands by
        assertFalse(bluetooth(LinkPicks(main = LinkPicks.CELLULAR, backup = LinkPicks.WIFI)).bluetoothPathEnabled)
        assertFalse(engineConfig(exit, ProfileValues.of("[Lines]\nbluetooth = off\n")).bluetoothPathEnabled)
    }
}
