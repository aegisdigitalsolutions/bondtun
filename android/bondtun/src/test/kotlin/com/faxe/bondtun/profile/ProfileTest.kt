// Profile tests for the S26 (plain JVM: ./gradlew :bondtun:testReleaseUnitTest).
package com.faxe.bondtun.profile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ProfileTest {
    /** What the S26 ran before profiles (android/bondtun Engine.kt). */
    private val s26 = ProfileCodec.firstProfile(
        wifi = true, cellular = true, shareWifi = false,
        teamKey = "s26teamkey", deviceName = "S26", skipApps = listOf("com.chase.sig.android"),
    )

    /** An iPhone profile, written the way the iPhone's template writes one. */
    private val iphone = """
        # Bondtun profile
        [General]
        dns-server = 1.1.1.1, 8.8.8.8
        dns-boost = true
        ipv6 = false
        include-all-networks = false
        on-demand = true
        location = Miami

        [Engine]
        scheduler = wlb-udp-pin
        path-mtu = 1280
        tun-mtu = 9000
        tcp-lane = true
        tcp-lane-max-flows = 16
        reinjection = deadline

        [Lines]
        wifi = off
        cellular = on
        borrow = true
        share = false
        team-key = s26teamkey
        device-name = iPhone

        [Rule]
        DST-PORT,5060,BOOST
        DOMAIN-SUFFIX,chase.com,DIRECT
        # DST-PORT,3478,BOOST

        [Location]
        Miami = mqvpn://104.64.96.147:10020?key=abc&pin=def
    """.trimIndent()

    @Test
    fun templateIsClean() {
        val p = ProfileCodec.parse(ProfileCodec.template())
        assertEquals(emptyList<Diagnostic>(), p.diagnostics)
        assertEquals("true", p.values[K.share])
        assertEquals("Android", p.values[K.deviceName])
        // iPhone-only settings are not offered here
        assertFalse(p.values.containsKey("general.on-demand"))
        assertFalse(p.values.containsKey(K.location))
    }

    @Test
    fun firstProfileIsWhatTheS26RanBefore() {
        val p = ProfileCodec.parse(s26)
        assertEquals(emptyList<Diagnostic>(), p.diagnostics)
        val e = EngineSettings.from(ProfileValues(p.values, p.rules), relayed = false)
        assertEquals("wlb-udp-pin", e.scheduler)
        assertTrue(e.requestServerScheduler)
        assertEquals(0, e.congestion) // bbr2
        assertNull(e.logLevel)
        assertTrue(e.reconnect)
        assertEquals(3, e.reconnectIntervalSec)
        assertEquals(listOf("1.1.1.1", "8.8.8.8", "1.0.0.1", "8.8.4.4"), e.dns)
        assertTrue(e.reorderEnabled)
        assertFalse(e.reorderFiberLte)
        assertEquals(listOf(443), e.reorderPorts)
        assertEquals(0, e.reorderMaxWaitMs)
        assertTrue(e.redundantEnabled)
        assertEquals(listOf(53), e.redundantPorts)
        assertFalse(e.tcpLane)
        assertEquals(-1, e.reinjection)
        assertEquals(-1L, e.recvRateLimit)
        assertTrue(e.multipath)
        assertEquals(0, e.pathMtu)
        assertFalse(e.pmtud)
        assertEquals(0, e.tunMtu)
        assertEquals(-1, e.bbr2FastConvergence)
        assertEquals(-1, e.bbr2RttvarCompensation)
        assertEquals(32, e.uploadQueuePackets)
        assertEquals(256 * 1024L, e.uploadFairQueueBytes)
        assertTrue(e.wifi && e.cellular && !e.wifiBackup && !e.cellularBackup)
        val v = ProfileValues(p.values, p.rules)
        assertTrue(v.bool(K.share))
        assertFalse(v.bool(K.shareWifi))
        assertEquals("s26teamkey", v.string(K.teamKey))
        assertEquals("S26", v.string(K.deviceName))
        assertEquals(listOf("com.chase.sig.android"), v.list(K.skipApps))
    }

    @Test
    fun writingChangesOnlyThatLine() {
        val before = ProfileCodec.parse(s26).values
        val after = LinkedHashMap(before)
        after[K.pathMTU] = "1280"
        val text = ProfileCodec.write(after, before, s26)
        val a = s26.split("\n")
        val b = text.split("\n")
        assertEquals(a.size, b.size)
        val changed = a.indices.filter { a[it] != b[it] }
        assertEquals(1, changed.size)
        assertEquals("path-mtu = 1280", b[changed[0]])
        assertEquals("1280", ProfileCodec.parse(text).values[K.pathMTU])
    }

    @Test
    fun settingNullGoesBackToTheDefault() {
        val text = ProfileCodec.set(s26, K.reconnectInterval, null)
        assertTrue(text.contains("# reconnect-interval = 3"))
        val v = ProfileValues.of(text)
        assertFalse(v.isSet(K.reconnectInterval))
        assertEquals(5, v.int(K.reconnectInterval))
        // and back: the commented line is reused, not duplicated
        val again = ProfileCodec.set(text, K.reconnectInterval, "7")
        assertEquals(1, again.split("\n").count { it.trim().startsWith("reconnect-interval") })
        assertEquals(7, ProfileValues.of(again).int(K.reconnectInterval))
    }

    @Test
    fun advancedKeysTurnOnFromTheirNote() {
        val text = ProfileCodec.set(s26, K.reinjection, "deadline")
        assertEquals(1, text.split("\n").count { it.contains("reinjection =") })
        assertEquals("deadline", ProfileValues.of(text).string(K.reinjection))
    }

    @Test
    fun pastingAnIPhoneProfileKeepsThisPhonesOwnParts() {
        val text = ProfileCodec.pasteKeepingLocal(iphone, s26)
        val p = ProfileCodec.parse(text)
        val v = ProfileValues(p.values, p.rules)
        // the iPhone's engine settings come over
        assertEquals(1280, v.int(K.pathMTU))
        assertEquals(9000, v.int(K.tunMTU))
        assertTrue(v.bool(K.tcpLane))
        assertEquals(16, v.int(K.tcpLaneMaxFlows))
        assertEquals("deadline", v.string(K.reinjection))
        assertEquals(listOf("1.1.1.1", "8.8.8.8"), v.list(K.dnsServer))
        // this phone's lines, sharing, name and skip list stay
        assertEquals("on", v.string(K.wifi))
        assertTrue(v.bool(K.share))
        assertEquals("S26", v.string(K.deviceName))
        assertEquals("s26teamkey", v.string(K.teamKey))
        assertEquals(listOf("com.chase.sig.android"), v.list(K.skipApps))
        // iPhone-only settings stay in the file as pasted (this phone doesn't use them)
        assertEquals("true", p.values["general.on-demand"])
        assertTrue(text.contains("on-demand = true"))
        assertEquals("Miami", p.values[K.location])
        assertEquals("true", p.values["lines.borrow"])
        // its rules and location links come along
        assertEquals(listOf(5060), v.boostPorts)
        assertEquals(listOf("Miami" to "mqvpn://104.64.96.147:10020?key=abc&pin=def"), p.locations)
        val e = EngineSettings.from(v, relayed = false)
        assertEquals(listOf(5060, 53), e.redundantPorts)
        assertEquals(1, e.congestion) // auto with copies: bbr, as on the iPhone
        assertEquals(125_000_000L, e.recvRateLimit)
        assertEquals(1, e.reinjection)
        assertEquals(16, e.tcpLaneMaxFlows)
    }

    @Test
    fun pastingTakesTheTeamKeyWhenThisPhoneHasNone() {
        val bare = ProfileCodec.firstProfile(true, true, false, "", "S26", emptyList())
        val v = ProfileValues.of(ProfileCodec.pasteKeepingLocal(iphone, bare))
        assertEquals("s26teamkey", v.string(K.teamKey))
        assertEquals("S26", v.string(K.deviceName))
    }

    @Test
    fun badLinesAreReportedAndKeepTheDefault() {
        val text = """
            [Engine]
            path-mtu = 1000
            scheduler = fastest
            speed = 11
            this is not a setting
            reorder = true
            reorder = false

            [Rule]
            DST-PORT,5060,DIRECT
            DOMAIN,https://x.com,DIRECT
            nonsense

            [Location]
            Home = http://example.com

            [Proxy]
        """.trimIndent()
        val p = ProfileCodec.parse(text)
        val v = ProfileValues(p.values, p.rules)
        assertEquals(0, v.int(K.pathMTU))
        assertEquals("wlb-udp-pin", v.string(K.scheduler))
        assertFalse(v.bool(K.reorder))
        val errors = p.diagnostics.filter { it.isError }.map { it.line to it.message }
        assertEquals(2 to "path-mtu must be 0 or 1280-1500. Using the default instead.", errors[0])
        assertEquals(3, errors[1].first)
        assertEquals(5 to "Expected  setting = value", errors[2])
        assertEquals(10 to "DST-PORT rules take BOOST", errors[3])
        assertEquals(11, errors[4].first)
        assertEquals(12, errors[5].first)
        assertEquals(15, errors[6].first)
        val warnings = p.diagnostics.filter { !it.isError }.map { it.line }
        assertEquals(listOf(4, 7, 17), warnings)
    }

    @Test
    fun copySettings() {
        fun engine(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\n$extra\n"), relayed = false)
        val all = engine("copy-to-every-line = all-udp")
        assertTrue(all.redundantEnabled)
        assertEquals(emptyList<Int>(), all.redundantPorts)
        val none = EngineSettings.from(ProfileValues.of("[General]\ndns-boost = false\n"), relayed = false)
        assertFalse(none.redundantEnabled)
        assertEquals(0, none.congestion) // auto without copies: bbr2
        val ports = engine("copy-to-every-line = 5060, 3478")
        assertEquals(listOf(5060, 3478, 53), ports.redundantPorts)
        val capped = engine("download-limit-mbps = 100")
        assertEquals(12_500_000L, capped.recvRateLimit)
        val relayedLane = EngineSettings.from(ProfileValues.of("[Engine]\ntcp-lane = true\n"), relayed = true)
        assertFalse(relayedLane.tcpLane)
        assertEquals(-1L, relayedLane.recvRateLimit)
        val backup = EngineSettings.from(ProfileValues.of("[Lines]\ncellular = backup\nwifi = off\n"), relayed = false)
        assertTrue(backup.cellular && backup.cellularBackup && !backup.wifi)
    }

    @Test
    fun bondTunIsTheDefault() {
        val e = EngineSettings.from(ProfileValues.of(ProfileCodec.template()), relayed = false)
        assertEquals(0, e.faxeMtu)
        assertFalse(e.tcpLane)
        assertEquals("bond-tun", ProfileKeys.byId.getValue(K.mode).defaultValue)
    }

    @Test
    fun faxeTunTurnsTheLaneOnAndSetsTheSize() {
        fun engine(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\nmode = faxe-tun\n$extra\n"), relayed = false)
        val faxe = engine("")
        assertEquals(9000, faxe.faxeMtu)
        assertTrue(faxe.tcpLane) // tcp-lane = false is overridden: Faxe Tun needs the lane
        assertEquals(2, faxe.tcpLaneMode)
        assertEquals(125_000_000L, faxe.recvRateLimit) // the lane's usual download cap
        assertEquals(4000, engine("faxe-mtu = 4000").faxeMtu)
        assertEquals(2, engine("tcp-lane-mode = raw").tcpLaneMode) // raw means no lane: auto instead
        assertEquals(0, engine("tcp-lane-mode = stream").tcpLaneMode)
        assertEquals(9000, engine("faxe-mtu = 20000").faxeMtu) // out of range: the default
    }

    @Test
    fun faxeTunRunsAsBondTunThroughYourServer() {
        val e = EngineSettings.from(ProfileValues.of("[Engine]\nmode = faxe-tun\n"), relayed = true)
        assertEquals(0, e.faxeMtu)
        assertFalse(e.tcpLane)
    }

    @Test
    fun pastingAProfileWithoutFaxeTunKeepsThisPhones() {
        val local = "[Engine]\nmode = faxe-tun\nfaxe-mtu = 6000\n"
        val kept = ProfileCodec.parse(ProfileCodec.pasteKeepingLocal("[Engine]\nscheduler = minrtt\n", local)).values
        assertEquals("faxe-tun", kept[K.mode])
        assertEquals("6000", kept[K.faxeMTU])
        assertEquals("minrtt", kept[K.scheduler])
        val taken = ProfileCodec.parse(ProfileCodec.pasteKeepingLocal("[Engine]\nmode = bond-tun\n", local)).values
        assertEquals("bond-tun", taken[K.mode]) // a profile that says which one wins
    }

    @Test
    fun holdLimitIsThePhonesOwnAndSetsHeldPackets() {
        fun engine(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\n$extra\n"), relayed = false)
        assertEquals("35", ProfileKeys.byId.getValue(K.holdLimit).defaultValue) // about the engine's own 16384
        assertEquals(16681, engine("").holdPackets) // 35 MB at 2200 bytes a held packet
        assertEquals(3813, engine("hold-limit = 8").holdPackets)
        assertEquals(16681, engine("hold-limit = 1").holdPackets) // out of range: the default
        assertEquals(listOf(2), ProfileCodec.parse("[Engine]\nhold-limit = 1\n").diagnostics.filter { it.isError }.map { it.line })
    }

    @Test
    fun memoryGuardIsTheIPhonesOnly() {
        assertFalse(ProfileKeys.byId.getValue(K.memoryGuard).onThisPhone)
    }

    @Test
    fun pastingAProfileWithoutHoldLimitKeepsThisPhones() {
        val local = "[Engine]\nhold-limit = 20\nmemory-guard = 40\n"
        val kept = ProfileCodec.parse(ProfileCodec.pasteKeepingLocal("[Engine]\nscheduler = minrtt\n", local)).values
        assertEquals("20", kept[K.holdLimit])
        assertEquals("40", kept[K.memoryGuard])
    }

    @Test
    fun modeAndSizeAreChecked() {
        val p = ProfileCodec.parse("[Engine]\nmode = turbo\nfaxe-mtu = 100\n")
        assertEquals(listOf(2, 3), p.diagnostics.filter { it.isError }.map { it.line })
    }

    @Test
    fun addresses() {
        for (ok in listOf("1.1.1.1", "0.0.0.0", "255.255.255.255", "::1", "fe80::1", "2001:db8::", "::ffff:1.2.3.4",
            "2001:0db8:0000:0000:0000:ff00:0042:8329")) {
            assertTrue(ok, ProfileKey.isIP(ok))
        }
        for (bad in listOf("1.1.1", "256.1.1.1", "01.2.3.4", "1.2.3.4.5", "a.b.c.d", "1::2::3", ":::", "12345::",
            "1:2:3:4:5:6:7:8:9", "dns.google", "")) {
            assertFalse(bad, ProfileKey.isIP(bad))
        }
        assertEquals("17.0.0.0/8", Cidr.normalize("17.0.0.0/8"))
        assertEquals("1.2.3.4/32", Cidr.normalize("1.2.3.4"))
        assertNull(Cidr.normalize("1.2.3.4/33"))
    }

    @Test
    fun keysMatchTheIPhone() {
        // every key the iPhone has (ios/App/ProfileKeys.swift), so a pasted iPhone profile reads cleanly
        val iphoneKeys = listOf(
            "general.location", "general.dns-server", "general.dns-boost", "general.ipv6", "general.kill-switch",
            "general.include-all-networks", "general.exclude-local-networks", "general.exclude-apns",
            "general.exclude-cellular-services", "general.exclude-device-communication", "general.enforce-routes",
            "general.disconnect-on-sleep", "general.auto-reconnect", "general.reconnect-interval", "general.on-demand",
            "general.pause-on-wifi", "general.pause-on-cellular", "general.log-level",
            "engine.mode", "engine.faxe-mtu", "engine.scheduler", "engine.server-scheduler", "engine.congestion", "engine.bbr2-fast-convergence",
            "engine.bbr2-rttvar-compensation", "engine.copy-to-every-line", "engine.reorder", "engine.reorder-ports",
            "engine.reorder-profile", "engine.reorder-max-wait-ms", "engine.tcp-lane", "engine.tcp-lane-mode",
            "engine.tcp-lane-max-flows", "engine.tcp-lane-idle-timeout", "engine.reinjection",
            "engine.download-limit-mbps", "engine.multipath", "engine.path-mtu", "engine.pmtud", "engine.tun-mtu",
            "engine.upload-queue", "engine.upload-fair-queue-kb", "engine.hold-limit", "engine.memory-guard",
            "lines.wifi", "lines.cellular", "lines.borrow", "lines.borrowed-lines", "lines.share", "lines.team-key",
            "lines.device-name", "lines.peers",
        )
        for (id in iphoneKeys) assertTrue(id, ProfileKeys.byId.containsKey(id))
        assertEquals(iphoneKeys.size + 2, ProfileKeys.all.size) // + skip-apps and share-wifi
    }
}
