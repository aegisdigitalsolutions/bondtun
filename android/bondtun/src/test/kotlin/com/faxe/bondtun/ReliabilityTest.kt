// The S26's reliability checklist (More → Staying connected).
// Plain JVM: ./gradlew :bondtun:testReleaseUnitTest
package com.faxe.bondtun

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReliabilityTest {
    private fun checks(
        unrestricted: Boolean = true,
        backgroundRestricted: Boolean = false,
        dataSaver: Int = Reliability.DATA_SAVER_OFF,
        alwaysOn: Boolean? = true,
        lockdown: Boolean? = false,
        goDirectAfterSec: Int = 0,
    ) = Reliability.checks(unrestricted, backgroundRestricted, dataSaver, alwaysOn, lockdown, goDirectAfterSec)

    @Test
    fun allSetNothingToFix() {
        assertTrue(checks().all { it.ok })
    }

    @Test
    fun batteryRestrictedIsFlaggedWithItsFix() {
        val c = checks(unrestricted = false).single { !it.ok }
        assertEquals(Fix.BATTERY, c.fix)
    }

    @Test
    fun backgroundRestrictedIsFlagged() {
        assertEquals(Fix.APP_SETTINGS, checks(backgroundRestricted = true).single { !it.ok }.fix)
    }

    @Test
    fun dataSaverOnIsFlaggedAllowedIsFine() {
        assertEquals(Fix.DATA_SAVER, checks(dataSaver = Reliability.DATA_SAVER_ON).single { !it.ok }.fix)
        assertTrue(checks(dataSaver = Reliability.DATA_SAVER_ALLOWED).all { it.ok })
    }

    @Test
    fun alwaysOnOffIsFlaggedUnknownIsNot() {
        assertEquals(Fix.VPN_SETTINGS, checks(alwaysOn = false).single { !it.ok }.fix)
        assertTrue(checks(alwaysOn = null, lockdown = null).all { it.ok })
    }

    @Test
    fun lockdownWithGoDirectAfterIsAConflict() {
        assertFalse(checks(lockdown = true, goDirectAfterSec = 30).all { it.ok })
        assertTrue(checks(lockdown = true, goDirectAfterSec = 0).all { it.ok })
    }
}
