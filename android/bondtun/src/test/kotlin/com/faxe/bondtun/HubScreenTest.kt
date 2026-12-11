package com.faxe.bondtun

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HubScreenTest {
    @Test fun theScreenStaysOnWhileBondtunIsOnAndTheSettingIsOn() {
        assertTrue(HubScreen.staysOn(setting = true, bondtunOn = true))
    }

    @Test fun itSleepsAsUsualWhenBondtunIsOff() {
        assertFalse(HubScreen.staysOn(setting = true, bondtunOn = false))
    }

    @Test fun itSleepsAsUsualWhenTheSettingIsOff() {
        assertFalse(HubScreen.staysOn(setting = false, bondtunOn = true))
    }

    @Test fun aMinuteUntouchedDimsItAndATouchBringsItBack() {
        assertEquals(HubScreen.NORMAL, HubScreen.brightness(staysOn = true, untouchedMs = 59_000))
        assertEquals(HubScreen.DIM, HubScreen.brightness(staysOn = true, untouchedMs = HubScreen.DIM_AFTER_MS))
        assertEquals(HubScreen.NORMAL, HubScreen.brightness(staysOn = true, untouchedMs = 0))
    }

    @Test fun itNeverDimsWhenTheScreenIsntBeingKeptOn() {
        assertEquals(HubScreen.NORMAL, HubScreen.brightness(staysOn = false, untouchedMs = 10 * 60_000))
    }
}
