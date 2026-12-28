// When the S26 adds, keeps, benches and drops a line it borrows
// (tools/android/BorrowPolicy.kt).
package com.faxe.bondtun

import com.mqvpn.sdk.core.borrow.BorrowPolicy
import com.mqvpn.sdk.core.borrow.LineHealth
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BorrowPolicyTest {
    private val phone = "192.168.43.20"
    private val good = LineHealth(lastStatus = 1, ackedAgoMs = 300, refusedMs = 0, srttMs = 60, bestOtherMs = 50)

    private fun borrowing(limit: Int = 1000): BorrowPolicy = BorrowPolicy(limit, 0).also {
        assertEquals("iPhone cell", it.offer(phone, "iPhone", 1, 0))
        it.added(phone, "iPhone cell", 0)
    }

    @Test
    fun asksOftenAtFirstThenEveryTenSeconds() {
        val p = BorrowPolicy(1000, 0)
        assertTrue(p.probeDue(0))
        assertFalse(p.probeDue(1000))
        assertTrue(p.probeDue(2000))
        assertTrue(p.probeDue(21_000))
        assertFalse(p.probeDue(23_000))
        assertTrue(p.probeDue(31_000))
    }

    @Test
    fun takesOnlyCellular() {
        val p = BorrowPolicy(1000, 0)
        assertNull(p.offer(phone, "iPhone", 0, 0)) // nothing to lend now
        assertNull(p.offer(phone, "iPhone", 2, 0)) // Wi-Fi only: on this phone's hotspot that is this phone's own line
        assertEquals("iPhone cell", p.offer(phone, "iPhone", 3, 0))
    }

    @Test
    fun oneLinePerDevice() {
        val p = borrowing()
        assertNull(p.offer(phone, "iPhone", 1, 100))
        // the same device at its second address
        assertNull(p.offer("192.168.1.9", "iPhone", 1, 100))
        assertEquals("iPad cell", p.offer("192.168.43.21", "iPad", 1, 100))
    }

    @Test
    fun namesFitTheEngine() {
        assertEquals("iPhone cell", BorrowPolicy.label("iPhone", phone))
        assertEquals("Sam's iPho cell", BorrowPolicy.label("Sam's iPhone 18 Pro", phone))
        assertEquals("192.168.43 cell", BorrowPolicy.label("  ", phone))
        // cut between characters, never inside one
        val emoji = BorrowPolicy.label("phone\uD83D\uDE00\uD83D\uDE00\uD83D\uDE00", phone)
        assertEquals("phone\uD83D\uDE00 cell", emoji)
        assertTrue(emoji.toByteArray().size <= 15)
    }

    @Test
    fun aBorrowedLineIsToldFromThePhonesOwn() {
        for (own in listOf("cellular-101", "wifi-100", "ethernet-3", "bluetooth-7")) assertFalse(BorrowPolicy.isBorrowed(own))
        for (name in listOf("iPhone", "wifi-phone", "cellphone", "")) {
            assertTrue(BorrowPolicy.isBorrowed(BorrowPolicy.label(name, phone)))
        }
    }

    @Test
    fun aGoodLineStays() {
        val p = borrowing()
        for (t in 1000L..120_000L step 1000) assertNull(p.check(phone, t, good))
    }

    @Test
    fun aPhoneThatLeavesIsDroppedInEightSeconds() {
        val p = borrowing()
        assertNull(p.check(phone, 60_000, good.copy(ackedAgoMs = 8000)))
        assertNotNull(p.check(phone, 60_100, good.copy(ackedAgoMs = 8100)))
        // gone from the table; not added again for 20 s
        p.removed(phone)
        assertNull(p.offer(phone, "iPhone", 1, 70_000))
        assertEquals("iPhone cell", p.offer(phone, "iPhone", 1, 80_100))
    }

    @Test
    fun aLenderThatNeverAnswersIsDropped() {
        val p = borrowing()
        val never = good.copy(lastStatus = -1, ackedAgoMs = -1)
        assertNull(p.check(phone, 8000, never))
        assertNotNull(p.check(phone, 8001, never))
    }

    @Test
    fun droppedAtOnceWhenTheLenderSaysNo() {
        assertNotNull(borrowing().check(phone, 1000, good.copy(lastStatus = 2)))
        assertNotNull(borrowing().check(phone, 1000, good.copy(lastStatus = 0)))
        assertNotNull(borrowing().check(phone, 1000, good.copy(refusedMs = 1000)))
        assertNull(borrowing().check(phone, 1000, good.copy(refusedMs = 999)))
    }

    @Test
    fun benchesALaggyLineAndLongerEachTime() {
        val p = borrowing()
        val slow = good.copy(srttMs = 1500, bestOtherMs = 60)
        for (t in 5000L..9000L step 1000) assertNull(p.check(phone, t, slow))
        assertNotNull(p.check(phone, 10_000, slow)) // 5 s in a row
        p.removed(phone)
        assertNull(p.offer(phone, "iPhone", 1, 39_999))
        assertEquals("iPhone cell", p.offer(phone, "iPhone", 1, 40_000))
        p.added(phone, "iPhone cell", 40_000)
        for (t in 45_000L..49_000L step 1000) assertNull(p.check(phone, t, slow))
        assertNotNull(p.check(phone, 50_000, slow))
        p.removed(phone)
        assertNull(p.offer(phone, "iPhone", 1, 109_999)) // 60 s this time
        assertEquals("iPhone cell", p.offer(phone, "iPhone", 1, 110_000))
    }

    @Test
    fun aSlowLineStaysWhenNothingElseIsBetter() {
        val every = listOf(
            good.copy(srttMs = 1500, bestOtherMs = 1200), // every line is slow
            good.copy(srttMs = 1500, bestOtherMs = null), // the only line
            good.copy(srttMs = 1500, bestOtherMs = 600), // under 3x
            good.copy(srttMs = 0, bestOtherMs = 60), // not measured yet
        )
        for (h in every) {
            val p = borrowing()
            for (t in 5000L..30_000L step 1000) assertNull("$h", p.check(phone, t, h))
        }
        val off = borrowing(limit = 0)
        for (t in 5000L..30_000L step 1000) {
            assertNull(off.check(phone, t, good.copy(srttMs = 9000, bestOtherMs = 60)))
        }
    }

    @Test
    fun oneGoodSecondStartsTheCountAgain() {
        val p = borrowing()
        val slow = good.copy(srttMs = 1500, bestOtherMs = 60)
        for (t in 5000L..9000L step 1000) assertNull(p.check(phone, t, slow))
        assertNull(p.check(phone, 9500, good))
        for (t in 10_000L..14_000L step 1000) assertNull(p.check(phone, t, slow))
        assertNotNull(p.check(phone, 15_000, slow))
    }

    @Test
    fun asksSharingDevicesButNeverItself() {
        val own = setOf("192.168.43.1", "100.64.3.9")
        assertEquals(
            listOf("192.168.43.20", "192.168.1.9"),
            BorrowPolicy.targets(listOf("192.168.43.20", "192.168.43.1", "192.168.1.9", "192.168.43.20"), own),
        )
        // only local IPv4 addresses, nothing to look up in DNS
        assertEquals(
            emptyList<String>(),
            BorrowPolicy.targets(listOf("8.8.8.8", "phone.example.com", "fe80::1", "", "10.0.0.999", "127.0.0.1"), own),
        )
        assertEquals(listOf("172.20.10.2"), BorrowPolicy.targets(listOf("172.20.10.2", "172.33.0.1"), own))
    }

    @Test
    fun theTokenIsTheOneTheLendersCheck() {
        // sha256("bondtun-relay|team")[0..8], as relay/test/harness.c and core/lender.go make it
        assertEquals("81eb1dd69b339e40", BorrowPolicy.token(" team ")!!.joinToString("") { "%02x".format(it) })
        assertNull(BorrowPolicy.token("  "))
    }

    @Test
    fun everyIphonesHotspotHasTheSameAddress() {
        val p = BorrowPolicy(1000, 0)
        val wifi = BorrowPolicy.key("172.20.10.1", null)
        val bluetooth = BorrowPolicy.key("172.20.10.1", 7)
        p.added(wifi, p.offer(wifi, "Jeffrey", 1, 0)!!, 0)
        assertEquals("AT&T cell", p.offer(bluetooth, "AT&T", 1, 0))
        // but the same device over both is one line
        assertNull(p.offer(bluetooth, "Jeffrey", 1, 0))
        assertEquals("172.20.10. cell", p.offer(bluetooth, "", 1, 0))
    }

    @Test
    fun movesFromBluetoothToWifiOnceItSettles() {
        val p = BorrowPolicy(1000, 0)
        val slow = BorrowPolicy.key("172.20.10.1", 7)
        val fast = "192.168.43.20"
        assertNull(p.replaces(fast, "iPhone", 1, 0)) // no line yet
        p.added(slow, p.offer(slow, "iPhone", 1, 0)!!, 0)
        assertNull(p.replaces(slow, "iPhone", 1, 1000))
        assertNull(p.replaces(fast, "iPhone", 1, 5000))
        assertNull(p.replaces(fast, "iPad", 1, 14_000)) // another device
        assertEquals(slow, p.replaces(fast, "iPhone", 1, 15_000))
        p.removed(slow)
        assertEquals("iPhone cell", p.offer(fast, "iPhone", 1, 15_000))
        p.added(fast, "iPhone cell", 15_000)
        assertNull(p.replaces(slow, "iPhone", 1, 60_000)) // never back while Wi-Fi works
    }

    @Test
    fun aLinkThatComesAndGoesIsNotFollowed() {
        val p = BorrowPolicy(1000, 0)
        val slow = BorrowPolicy.key("172.20.10.1", 7)
        p.added(slow, p.offer(slow, "iPhone", 1, 0)!!, 0)
        assertNull(p.replaces("192.168.43.20", "iPhone", 1, 5000))
        assertNull(p.replaces("192.168.43.20", "iPhone", 1, 60_000))
        assertEquals(slow, p.replaces("192.168.43.20", "iPhone", 1, 70_000))
    }

    @Test
    fun aSilentLinkIsLeftForAnother() {
        val p = BorrowPolicy(1000, 0)
        val bluetooth = BorrowPolicy.key("172.20.10.1", 7)
        p.added(phone, p.offer(phone, "iPhone", 1, 30_000)!!, 30_000)
        assertTrue(p.probeDue(38_000))
        assertNotNull(p.check(phone, 39_000, good.copy(ackedAgoMs = 9000)))
        p.removed(phone)
        assertTrue(p.probeDue(39_100)) // asks at once
        assertNull(p.offer(phone, "iPhone", 1, 39_200))
        assertEquals("iPhone cell", p.offer(bluetooth, "iPhone", 1, 39_200))
    }

    @Test
    fun aLaggyLineRestsOnEveryLink() {
        val p = borrowing()
        val slow = good.copy(srttMs = 3000)
        assertNull(p.check(phone, 6000, slow))
        assertNotNull(p.check(phone, 11_000, slow))
        p.removed(phone)
        assertNull(p.offer(BorrowPolicy.key("172.20.10.1", 7), "iPhone", 1, 12_000))
    }

    @Test
    fun whoIsOnALink() {
        assertTrue(LocalLinks.sameNet("172.20.10.1", "172.20.10.4", 28))
        assertFalse(LocalLinks.sameNet("172.20.10.17", "172.20.10.4", 28))
        assertFalse(LocalLinks.sameNet("nonsense", "172.20.10.4", 28))
    }

    @Test
    fun bluetoothInternetOfAPhoneAlreadyBorrowedIsTheSameSim() {
        // the iPhone answers on the Bluetooth link 7, and the S26's hotspot
        val seen = mapOf(BorrowPolicy.key("172.20.10.1", 7) to "iPhone", "192.168.43.20" to "iPhone", "192.168.43.21" to "iPad")
        val iphone = BorrowPolicy.label("iPhone", "")
        assertTrue(BorrowPolicy.covers(7, seen, setOf(iphone))) // borrowed over Bluetooth or the hotspot alike
        assertFalse(BorrowPolicy.covers(7, seen, emptySet())) // not borrowed, or it stopped answering
        assertFalse(BorrowPolicy.covers(7, seen, setOf(BorrowPolicy.label("iPad", "")))) // another phone's cellular
        assertFalse(BorrowPolicy.covers(77, seen, setOf(iphone))) // another link
        assertFalse(BorrowPolicy.covers(7, mapOf("192.168.43.20" to "iPhone"), setOf(iphone))) // nobody known at its other end
    }
}
