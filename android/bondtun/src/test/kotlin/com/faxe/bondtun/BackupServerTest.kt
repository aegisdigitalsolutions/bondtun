package com.faxe.bondtun

import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileCodec
import com.faxe.bondtun.profile.ProfileKeys
import com.faxe.bondtun.profile.ProfileValues
import com.mqvpn.sdk.core.backup.ServerSwitch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The backup server: picked and used by hand, by itself only with the switch on. The iPhone's tests check the same rules. */
class BackupServerTest {
    private val miami = Exit(id = "m", name = "Miami", host = "203.0.113.5", key = "one", pin = "p1")
    private val dallas = Exit(id = "d", name = "Dallas", host = "203.0.113.9", key = "two", pin = "p2")
    private val brazil = Exit(id = "b", name = "Brazil", host = "203.0.113.9", key = "two", relayed = true)
    private val both = AppConfig(exits = listOf(miami, dallas, brazil), activeExit = "m", backupExit = "d")

    // Picking and switching by hand

    @Test fun onlyAnotherServerCanBeTheBackup() {
        val sameHost = Exit(id = "s", name = "Miami 2", host = miami.host, port = 444, key = "one")
        assertEquals(listOf(dallas), both.copy(exits = both.exits + sameHost).backupChoices)
        assertNull(both.copy(backupExit = "b").backup)
        assertNull(both.copy(backupExit = null).backup)
        // a country in use leaves from somewhere else on purpose
        assertEquals(emptyList<Exit>(), both.copy(activeExit = "b").backupChoices)
    }

    @Test fun switchingByHandSwapsThemSoTheSameButtonGoesBack() {
        val there = both.usingBackup()
        assertEquals(dallas, there.currentExit)
        assertEquals(miami, there.backup)
        assertEquals(both, there.usingBackup())
        val none = both.copy(backupExit = null)
        assertEquals(none, none.usingBackup())
    }

    // By itself: off until it's turned on

    @Test fun itsOffUntilYouTurnItOn() {
        val off = ProfileValues.of("")
        assertFalse(off.bool(K.autoSwitch))
        assertNull(engineConfig(miami, off, backup = dallas).backupServer)
        val on = engineConfig(miami, ProfileValues.of("[General]\nauto-switch = true\n"), backup = dallas).backupServer!!
        assertEquals(dallas.host, on.host)
        assertEquals(dallas.key, on.key)
        assertEquals(dallas.pin, on.pin)
        assertEquals("www.google.com", on.siteName)
        assertNull(engineConfig(miami, ProfileValues.of("[General]\nauto-switch = true\n")).backupServer)
    }

    @Test fun eachPhoneKeepsItsOwnSwitch() {
        assertTrue(K.autoSwitch in ProfileCodec.deviceKeys)
        assertEquals("false", ProfileKeys.byId.getValue(K.autoSwitch).defaultValue)
        val kept = ProfileCodec.pasteKeepingLocal("[General]\nauto-switch = true\n", "[General]\n")
        assertFalse(ProfileValues.of(kept).bool(K.autoSwitch))
    }

    // When it switches

    @Test fun aServerGetsTwentySecondsToAnswer() {
        val s = ServerSwitch()
        assertFalse(s.isDue(0, waiting = true, hasLine = true))
        assertFalse(s.isDue(19_999, waiting = true, hasLine = true))
        assertTrue(s.isDue(20_000, waiting = true, hasLine = true))
        s.switched(20_000)
        assertTrue(s.onBackup)
    }

    @Test fun noSignalIsntTheServersFault() {
        val s = ServerSwitch()
        for (t in 0L..120_000L step 1000) assertFalse(s.isDue(t, waiting = true, hasLine = false))
        assertFalse(s.isDue(121_000, waiting = true, hasLine = true))
        assertFalse(s.isDue(140_000, waiting = true, hasLine = true))
        assertTrue(s.isDue(141_000, waiting = true, hasLine = true))
    }

    @Test fun itStaysOnTheBackupWhileThatAnswers() {
        val s = ServerSwitch()
        s.isDue(0, waiting = true, hasLine = true)
        s.switched(20_000)
        for (t in 21_000L..900_000L step 1000) assertFalse(s.isDue(t, waiting = false, hasLine = true))
        assertTrue(s.onBackup)
    }

    @Test fun withBothDownTheyTakeTurnsLessAndLessOften() {
        val s = ServerSwitch()
        val at = mutableListOf<Long>()
        for (t in 0L..300_000L step 1000) {
            if (s.isDue(t, waiting = true, hasLine = true)) {
                s.switched(t)
                at += t
            }
        }
        assertEquals(listOf(20_000L, 60_000L, 120_000L, 180_000L, 240_000L, 300_000L), at)
    }

    @Test fun aServerThatRefusesThisPhoneIsntTriedAgain() {
        val s = ServerSwitch()
        s.isDue(0, waiting = true, hasLine = true)
        s.wasRefused()
        assertTrue(s.canSwitch)
        s.switched(1000)
        assertFalse(s.canSwitch)
        assertFalse(s.isDue(200_000, waiting = true, hasLine = true))
        // until the next connection
        s.isDue(201_000, waiting = false, hasLine = true)
        assertTrue(s.canSwitch)
    }
}
