package com.faxe.bondtun

import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileCodec
import com.faxe.bondtun.profile.ProfileValues
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SharedProfileTest {
    private val s26 = """
        [General]
        dns-boost = true
        skip-apps = com.example.bank

        [Engine]
        congestion = bbr2
        scheduler = wlb-udp-pin

        [Lines]
        share = true
        # team-key = old-secret
        team-key = s26-secret
        device-name = S26
        both-sims = true

        [Location]
        Home = mqvpn://203.0.113.5:443?key=abc
    """.trimIndent()

    @Test fun aChangeMadeHereGoesToTheServer() {
        assertEquals(SharedProfile.Step.PUSH, SharedProfile.step(serverVersion = "aaaa", applied = "aaaa", changedHere = true))
        assertEquals(SharedProfile.Step.PUSH, SharedProfile.step(serverVersion = "", applied = "", changedHere = true))
    }

    @Test fun aNewVersionOnTheServerIsFetched() {
        assertEquals(SharedProfile.Step.FETCH, SharedProfile.step(serverVersion = "bbbb", applied = "aaaa", changedHere = false))
    }

    @Test fun anotherServersOldProfileIsntTaken() {
        fun step(version: String?, changed: Boolean = false) =
            SharedProfile.step(version, applied = "aaaa", changedHere = changed, otherServer = true)
        assertEquals(SharedProfile.Step.PUSH, step("old1"))
        assertEquals(SharedProfile.Step.PUSH, step(""))
        assertEquals(SharedProfile.Step.PUSH, step("aaaa", changed = true))
        assertEquals(SharedProfile.Step.NONE, step("aaaa"))
        assertEquals(SharedProfile.Step.NONE, step(null))
    }

    @Test fun nothingToDoWhenUpToDateOrTheServerHasNone() {
        assertEquals(SharedProfile.Step.NONE, SharedProfile.step(serverVersion = "aaaa", applied = "aaaa", changedHere = false))
        assertEquals(SharedProfile.Step.NONE, SharedProfile.step(serverVersion = "", applied = "", changedHere = false))
        assertEquals(SharedProfile.Step.NONE, SharedProfile.step(serverVersion = null, applied = "aaaa", changedHere = false))
    }

    @Test fun theServerGetsTheSettingsNotThisPhonesOwnParts() {
        val sent = SharedProfile.forServer(s26)
        assertTrue(sent.contains("congestion = bbr2"))
        assertTrue(sent.contains("dns-boost = true"))
        assertFalse(sent.contains("secret"))
        assertFalse(sent.contains("S26"))
        assertFalse(sent.contains("share = true"))
        assertFalse(sent.contains("both-sims"))
        assertFalse(sent.contains("com.example.bank"))
        assertFalse(sent.contains("mqvpn://"))
    }

    @Test fun takingTheSharedProfileKeepsThisPhonesOwnParts() {
        val iphone = """
            [Engine]
            congestion = bbr

            [Lines]
            share = false
            team-key = other
            device-name = iPhone
        """.trimIndent()
        val v = ProfileValues.of(SharedProfile.onThisPhone(iphone, s26))
        assertEquals("bbr", v.string(K.congestion))
        assertEquals("s26-secret", v.string(K.teamKey))
        assertEquals("S26", v.string(K.deviceName))
        assertTrue(v.bool(K.share))
        assertEquals(listOf("com.example.bank"), v.list(K.skipApps))
    }

    @Test fun aSharedProfileFromThisPhoneComesBackTheSame() {
        val back = ProfileValues.of(SharedProfile.onThisPhone(SharedProfile.forServer(s26), s26))
        val before = ProfileValues.of(s26)
        for (id in listOf(K.congestion, K.scheduler, K.dnsBoost, K.teamKey, K.deviceName, K.share, K.bothSims, K.borrowCellular)) {
            assertEquals(id, before.string(id), back.string(id))
        }
        assertEquals(before.list(K.skipApps), back.list(K.skipApps))
    }
}
