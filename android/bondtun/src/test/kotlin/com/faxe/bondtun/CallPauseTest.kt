package com.faxe.bondtun

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CallPauseTest {
    // android.media.AudioManager's modes
    private val normal = 0
    private val ringing = 1
    private val inCall = 2
    private val appCall = 3
    private val screening = 4

    @Test fun aRegularCallAnAppCallAndRingingAreCalls() {
        assertTrue(CallPause.inCall(inCall))
        assertTrue(CallPause.inCall(appCall))
        assertTrue(CallPause.inCall(ringing))
        assertTrue(CallPause.inCall(screening))
    }

    @Test fun normalIsNoCall() {
        assertFalse(CallPause.inCall(normal))
    }

    @Test fun lendingPausesDuringACall() {
        assertTrue(CallPause.paused(setting = true, inCall = true, endedAgoMs = null))
    }

    @Test fun lendingComesBackAShortWhileAfterTheCallEnds() {
        assertTrue(CallPause.paused(setting = true, inCall = false, endedAgoMs = 2_000))
        assertFalse(CallPause.paused(setting = true, inCall = false, endedAgoMs = CallPause.RESUME_AFTER_MS))
        assertFalse(CallPause.paused(setting = true, inCall = false, endedAgoMs = null))
    }

    @Test fun withTheSettingOffLendingNeverPauses() {
        assertFalse(CallPause.paused(setting = false, inCall = true, endedAgoMs = null))
    }
}
