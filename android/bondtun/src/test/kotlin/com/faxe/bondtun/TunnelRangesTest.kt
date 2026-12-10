// The tunnel's own addresses stay inside the tunnel on Android 13+, where the
// private ranges (LOCAL_RANGES) are sent to the local network instead.
// Plain JVM: ./gradlew :bondtun:testReleaseUnitTest
package com.faxe.bondtun

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TunnelRangesTest {
    private fun v4(s: String): Long =
        s.split('.').fold(0L) { acc, part -> (acc shl 8) or part.toLong() }

    private fun covers(cidr: String, ip: String): Boolean {
        val len = cidr.substringAfter('/').toInt()
        val mask = if (len == 0) 0L else (0xFFFFFFFFL shl (32 - len)) and 0xFFFFFFFFL
        return (v4(cidr.substringBefore('/')) and mask) == (v4(ip) and mask)
    }

    private fun inside(ranges: List<String>, ip: String) = ranges.any { covers(it, ip) }

    @Test
    fun theServerAgentIsInside() {
        // The server hands out a /32 (10.8.0.11/32); its agent is at 10.8.0.1.
        assertTrue(inside(tunnelRanges("10.8.0.11"), "10.8.0.1"))
    }

    @Test
    fun devicesOnTheMainLinkAreInside() {
        assertTrue(inside(tunnelRanges("10.8.0.11"), "10.8.0.2"))
        assertTrue(inside(tunnelRanges("10.8.0.11"), "10.8.0.254"))
    }

    @Test
    fun devicesOnCountryLocationsAreInside() {
        // tools/exit-locations.sh: location i is 10.9.i.0/24
        assertTrue(inside(tunnelRanges("10.8.0.11"), "10.9.1.5"))
        assertTrue(inside(tunnelRanges("10.8.0.11"), "10.9.7.20"))
    }

    @Test
    fun onACountryLocationItsGatewayAndTheMainLinkAreInside() {
        val r = tunnelRanges("10.9.3.8")
        assertTrue(inside(r, "10.9.3.1"))
        assertTrue(inside(r, "10.8.0.2"))
    }

    @Test
    fun aServerWithItsOwnSubnetStillHasItsGatewayInside() {
        assertTrue(inside(tunnelRanges("10.66.3.7"), "10.66.3.1"))
    }

    @Test
    fun theLocalNetworksStayOutside() {
        val r = tunnelRanges("10.8.0.11")
        assertTrue(!inside(r, "10.0.0.5"))
        assertTrue(!inside(r, "10.1.1.1"))
        assertTrue(!inside(r, "192.168.1.168"))
    }

    @Test
    fun noRangeTwice() {
        val r = tunnelRanges("10.8.0.11")
        assertEquals(r.distinct(), r)
    }

    @Test
    fun aBadAddressStillKeepsBondtunsRanges() {
        val r = tunnelRanges("")
        assertTrue(inside(r, "10.8.0.1"))
        assertTrue(inside(r, "10.9.1.1"))
    }
}
