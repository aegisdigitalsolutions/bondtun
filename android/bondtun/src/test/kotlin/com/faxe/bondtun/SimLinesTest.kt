// Which SIMs get their own data line request (profile: [Lines] both-sims).
// Plain JVM: ./gradlew :bondtun:testReleaseUnitTest
package com.faxe.bondtun

import org.junit.Assert.assertEquals
import org.junit.Test

class SimLinesTest {
    @Test
    fun theOtherSimGetsALineTheDataSimAlreadyHasOne() {
        assertEquals(listOf(2), otherSims(active = listOf(1, 2), dataSub = 1))
        assertEquals(listOf(1), otherSims(active = listOf(1, 2), dataSub = 2))
    }

    @Test
    fun oneSimNothingToAdd() {
        assertEquals(emptyList<Int>(), otherSims(active = listOf(3), dataSub = 3))
    }

    @Test
    fun noDataSimNothingIsAsked() {
        // with no data SIM chosen, asking for a SIM's data could make Android switch to it
        assertEquals(emptyList<Int>(), otherSims(active = listOf(1, 2), dataSub = -1))
    }

    @Test
    fun invalidAndRepeatedIdsAreLeftOut() {
        assertEquals(listOf(2), otherSims(active = listOf(-1, 1, 2, 2), dataSub = 1))
    }
}
