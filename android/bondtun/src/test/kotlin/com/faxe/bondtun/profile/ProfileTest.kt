// Profile tests for the S26 (plain JVM: ./gradlew :bondtun:testReleaseUnitTest).
package com.faxe.bondtun.profile

import com.faxe.bondtun.cellularLine
import com.faxe.bondtun.goDirectAfterSec
import com.faxe.bondtun.shareWifi
import com.faxe.bondtun.wifiLane
import com.faxe.bondtun.wifiLine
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
        assertEquals(2, e.logLevel) // warn: errors and problems only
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
        assertEquals("auto", v.string(K.wifi))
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
        assertEquals(1000, v.int(K.pathMTU)) // kept as typed...
        assertEquals(0, EngineSettings.from(v, relayed = false).pathMtu) // ...but under what the engine takes: its default
        assertEquals("wlb-udp-pin", v.string(K.scheduler))
        assertFalse(v.bool(K.reorder))
        val errors = p.diagnostics.filter { it.isError }.map { it.line to it.message }
        assertEquals(3, errors[0].first)
        assertEquals(5 to "Expected  setting = value", errors[1])
        assertEquals(10 to "DST-PORT rules take BOOST", errors[2])
        assertEquals(11, errors[3].first)
        assertEquals(12, errors[4].first)
        assertEquals(15, errors[5].first)
        val warnings = p.diagnostics.filter { !it.isError }
        assertEquals(listOf(2, 4, 7, 17), warnings.map { it.line })
        assertEquals(
            "path-mtu: 1000 is outside the 1280-9000 the engine takes, so it keeps its default (the iPhone does the same).",
            warnings[0].message,
        )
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
        // lane: Wi-Fi only links devices, so it is not a line of the tunnel
        val lane = EngineSettings.from(ProfileValues.of("[Lines]\nwifi = lane\n"), relayed = false)
        assertTrue(lane.cellular && !lane.wifi && !lane.wifiBackup)
    }

    @Test
    fun laneNeverLendsWifi() {
        val lane = ProfileValues.of("[Lines]\nwifi = lane\nshare-wifi = true\n")
        assertTrue(lane.wifiLane)
        assertFalse(lane.wifiLine)
        assertFalse(lane.shareWifi)
        val on = ProfileValues.of("[Lines]\nwifi = on\nshare-wifi = true\n")
        assertTrue(on.wifiLine && on.shareWifi && !on.wifiLane)
    }

    @Test
    fun dnsBytesTellWhoseInternetAWifiIs() {
        val q = DnsWire.query(0x1234, "myip.opendns.com", DnsWire.TYPE_A)
        assertEquals(12 + 18 + 4, q.size)
        val r = q.copyOf().also { it[2] = 0x81.toByte(); it[3] = 0x80.toByte(); it[7] = 1 } +
            byteArrayOf(0xC0.toByte(), 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 64, 177.toByte(), 49, 68)
        assertEquals(listOf("64.177.49.68"), DnsWire.answers(r, 0x1234, DnsWire.TYPE_A).mapNotNull { DnsWire.ipv4(it) })
        assertTrue(DnsWire.answers(r, 0x9999, DnsWire.TYPE_A).isEmpty())
        assertEquals("68.49.177.64.origin.asn.cymru.com", DnsWire.asnName("64.177.49.68"))
        val txt = byteArrayOf(30) + "7018 | 12.0.0.0/9 | US | arin ".toByteArray()
        assertEquals(7018, DnsWire.asn(DnsWire.txt(txt)))
        assertTrue(7018 in DnsWire.cappedAsns && 21928 !in DnsWire.cappedAsns)
    }

    @Test
    fun oldDefaultsMoveToTheNewOnes() {
        val up = ProfileValues.of(ProfileCodec.upgradeDefaults("[Lines]\nwifi = on\nshare = false\ncellular = backup\n"))
        assertEquals("auto", up.string(K.wifi))
        assertFalse(up.bool(K.share))
        assertEquals("backup", up.string(K.cellular))
        assertEquals("lane", ProfileValues.of(ProfileCodec.upgradeDefaults("[Lines]\nwifi = lane\n")).string(K.wifi))
    }

    /**
     * Jeff's standing rule: bulk never goes out an AT&T Wi-Fi (the box or the
     * hotspot, 100 GB caps). There Wi-Fi only links the devices; the phone's
     * own cellular stays a line and nothing lends the Wi-Fi. Any other Wi-Fi
     * is still a line, so the tunnel works on any network.
     */
    @Test
    fun rule_bulkNeverLeavesThroughAnAttWifi() {
        var dir: java.io.File? = java.io.File("").absoluteFile
        while (dir != null && !java.io.File(dir, "profiles/Bondtun.conf").exists()) dir = dir.parentFile
        val published = java.io.File(dir ?: error("profiles/Bondtun.conf is missing"), "profiles/Bondtun.conf").readText()
        val profiles = mapOf(
            "new install" to ProfileCodec.template(),
            "published profile" to published,
            "old profile with wifi = on" to ProfileCodec.upgradeDefaults("[Lines]\nwifi = on\nshare-wifi = true\n"),
            "auto, share-wifi on" to "[Lines]\nwifi = auto\nshare-wifi = true\n",
        )
        val list = ProfileValues.of("").list(K.cappedGateways)
        val attAsn = DnsWire.cappedAsns
        assertTrue("AT&T box and hotspot owners", 7018 in attAsn && 20057 in attAsn)
        val att = mapOf(
            "AT&T box by router" to WifiCap.decide(null, listOf("192.168.1.254"), null, list),
            "AT&T router by LAN name" to WifiCap.decide(null, listOf("192.168.1.1"), "attlocal.net", list),
            "AT&T hotspot by owner" to WifiCap.decide(20057 in attAsn, listOf("192.168.0.1"), null, list),
            "AT&T box by owner" to WifiCap.decide(7018 in attAsn, listOf("10.0.0.1"), null, list),
        )
        for ((how, capped) in att) assertTrue("$how is capped", capped)
        assertFalse("other Wi-Fi is a line", WifiCap.decide(21928 in attAsn, listOf("192.168.1.1"), "lan", list))
        assertFalse("owner not known yet, other router: a line", WifiCap.decide(null, listOf("192.168.0.1"), null, list))
        for ((name, text) in profiles) {
            val p = ProfileValues.of(text)
            assertEquals("$name: wifi", "auto", p.string(K.wifi))
            assertTrue("$name: Wi-Fi is a line elsewhere", EngineSettings.from(p, relayed = false).wifi)
            assertFalse("$name: no Wi-Fi line on AT&T", EngineSettings.from(p, relayed = false, cappedWifi = true).wifi)
            assertTrue("$name: own cellular stays", EngineSettings.from(p, relayed = false, cappedWifi = true).cellular)
            try {
                WifiCap.update(WifiCap.Look(true, "192.168.1.254"))
                assertTrue("$name: lane", p.wifiLane)
                assertFalse("$name: no Wi-Fi line", p.wifiLine)
                assertFalse("$name: Wi-Fi never lent", p.shareWifi)
                assertTrue("$name: cellular line", p.cellularLine)
            } finally {
                WifiCap.update(WifiCap.Look())
            }
        }
    }

    @Test
    fun autoIsALaneOnlyOnACappedWifi() {
        val list = ProfileValues.of("").list(K.cappedGateways)
        assertEquals(listOf("192.168.1.254"), list)
        assertTrue(WifiCap.matches(listOf("192.168.1.254"), null, list))
        assertTrue(WifiCap.matches(listOf("192.168.1.1"), "attlocal.net", list))
        assertFalse(WifiCap.matches(listOf("192.168.1.1"), "lan", list))
        assertFalse(WifiCap.matches(emptyList(), null, list))
        val auto = ProfileValues.of("[Lines]\nshare-wifi = true\n")
        assertEquals("auto", auto.string(K.wifi))
        assertTrue(EngineSettings.from(auto, relayed = false).wifi)
        assertFalse(EngineSettings.from(auto, relayed = false, cappedWifi = true).wifi)
        assertTrue(EngineSettings.from(ProfileValues.of("[Lines]\nwifi = on\n"), relayed = false, cappedWifi = true).wifi)
        try {
            assertTrue(WifiCap.update(WifiCap.Look(true, "192.168.1.254")))
            assertFalse(WifiCap.update(WifiCap.Look(true, "192.168.1.254")))
            assertTrue(auto.wifiLane && !auto.wifiLine && !auto.shareWifi)
        } finally {
            WifiCap.update(WifiCap.Look())
        }
        assertTrue(auto.wifiLine && auto.shareWifi && !auto.wifiLane)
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
        assertEquals(20000, engine("faxe-mtu = 20000").faxeMtu) // unusual, used anyway (the engine keeps it under its largest)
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
        assertEquals(476, engine("hold-limit = 1").holdPackets) // unusual, used anyway
        assertEquals(Int.MAX_VALUE, engine("hold-limit = 2147483647").holdPackets) // as much as the number holds
        val d = ProfileCodec.parse("[Engine]\nhold-limit = 1\n").diagnostics
        assertEquals(emptyList<Int>(), d.filter { it.isError }.map { it.line })
        assertEquals(listOf(2 to "hold-limit: 1 is outside the usual 2-64. Using it anyway."), d.filter { !it.isError }.map { it.line to it.message })
    }

    @Test
    fun deadAfterIs20UnlessSet() {
        fun engine(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\n$extra\n"), relayed = false)
        assertEquals("20", ProfileKeys.byId.getValue(K.deadAfter).defaultValue) // not the engine's own 120 s
        assertEquals(20_000, engine("").deadAfterMs)
        assertEquals(20_000, engine("dead-after = 20").deadAfterMs)
        assertEquals(5_000, engine("dead-after = 5").deadAfterMs) // under 20 (keepalives every 15 s): unusual, used anyway
        assertEquals(Int.MAX_VALUE, engine("dead-after = 99999999").deadAfterMs) // ms past what an Int holds: the most it holds
        assertEquals(0, engine("dead-after = -3").deadAfterMs) // nothing to wait: the engine's own
        val d = ProfileCodec.parse("[Engine]\ndead-after = 5\n").diagnostics
        assertEquals(listOf(false to 2), d.map { it.isError to it.line })
    }

    @Test
    fun goDirectAfterIs15UnlessSet() {
        // A dead server must never blackhole the phone: direct after 15 s unless set.
        assertEquals("15", ProfileKeys.byId.getValue(K.goDirectAfter).defaultValue)
        assertEquals(15, ProfileValues.of("").goDirectAfterSec)
        assertEquals(0, ProfileValues.of("[General]\ngo-direct-after = 0\n").goDirectAfterSec)
        assertEquals(30, ProfileValues.of("[General]\ngo-direct-after = 30\n").goDirectAfterSec)
        assertEquals(2, ProfileValues.of("[General]\ngo-direct-after = 2\n").goDirectAfterSec) // under 5: unusual, used anyway
        assertEquals(0, ProfileValues.of("[General]\ngo-direct-after = -2\n").goDirectAfterSec) // below 0: off
        assertEquals(listOf(false to 2), ProfileCodec.parse("[General]\ngo-direct-after = 2\n").diagnostics.map { it.isError to it.line })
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
    fun testModeTriesValuesOverTheProfile() {
        val base = ProfileValues.of("[Engine]\ncongestion = bbr2\nupload-limit-mbps = 20\n[BBR2]\ncwnd-gain = 3\n")
        val tried = EngineSettings.live(base, mapOf("bbr2.loss-threshold" to "10", "engine.follow-percent" to "125"))
        assertEquals(10.0, tried.ccValues.getValue("bbr2.loss-threshold"), 0.0)
        assertEquals(3.0, tried.ccValues.getValue("bbr2.cwnd-gain"), 0.0)
        assertEquals(20_000_000L, tried.uploadLimitBps)
        assertEquals(125, tried.followPercent)
        val undone = EngineSettings.live(base, emptyMap())
        assertEquals(mapOf("bbr2.cwnd-gain" to 3.0), undone.ccValues)
        assertEquals(0, undone.followPercent)
        assertEquals(20_000_000L, undone.uploadLimitBps)
        // sent as tried: the engine refuses a BBR number outside its own range, and the log says so
        assertEquals(500.0, EngineSettings.live(base, mapOf("bbr2.loss-threshold" to "500")).ccValues.getValue("bbr2.loss-threshold"), 0.0)
        assertNull(EngineSettings.live(base, mapOf("bbr2.loss-threshold" to "lots")).ccValues["bbr2.loss-threshold"])
    }

    @Test
    fun limitsSitAtTheTopOfEngineInPlainView() {
        val ids = listOf(K.downloadLimit, K.uploadLimit, K.followPercent, K.followWindow, K.followStart, K.uploadBurst)
        assertEquals(ids, ProfileKeys.keys("Engine").take(6).map { it.id })
        assertTrue(ids.all { !ProfileKeys.byId.getValue(it).advanced })
    }

    @Test
    fun limitsReachTheEngine() {
        fun e(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\n$extra\n"), relayed = false)
        val off = e("")
        assertEquals(0L, off.uploadLimitBps)
        assertEquals(0, off.followPercent)
        assertEquals(1000, off.followWindowMs)
        assertEquals(10_000_000L, off.followStartBps)
        assertEquals(64 * 1024, off.uploadBurstBytes)
        val set = e("upload-limit-mbps = 18\nfollow-percent = 125\nfollow-window-ms = 500\nfollow-start-mbps = 20\nupload-burst-kb = 32")
        assertEquals(18_000_000L, set.uploadLimitBps)
        assertEquals(125, set.followPercent)
        assertEquals(500, set.followWindowMs)
        assertEquals(20_000_000L, set.followStartBps)
        assertEquals(32 * 1024, set.uploadBurstBytes)
        assertEquals(0L, e("upload-limit-mbps = 0").uploadLimitBps)
        val odd = "[Engine]\nupload-limit-mbps = -1\nfollow-percent = 2000\nfollow-window-ms = 50\n"
        assertEquals(listOf(false to 2, false to 3, false to 4), ProfileCodec.parse(odd).diagnostics.map { it.isError to it.line })
        val used = e(odd.removePrefix("[Engine]\n"))
        assertEquals(0L, used.uploadLimitBps) // below 0: no limit
        assertEquals(2000, used.followPercent)
        assertEquals(50, used.followWindowMs)
        assertEquals(80_000_000_000_000L, e("upload-limit-mbps = 80000000").uploadLimitBps) // far past the usual, no overflow
        assertEquals(Int.MAX_VALUE, e("upload-burst-kb = 9999999").uploadBurstBytes)
        assertEquals(ProfileCodec.parse("[Engine]\nupload-limit-mbps = fast\n").diagnostics.map { it.isError }, listOf(true))
    }

    @Test
    fun bbrNumbersMatchTheEngineAndHaveNoPresets() {
        // every number the engine takes (tools/engine/cc_knobs.tsv) is a key with the same range
        // the repo's copy: CI builds this module inside the engine checkout, so look upward
        val tsv = generateSequence(java.io.File("").absoluteFile) { it.parentFile }
            .map { java.io.File(it, "tools/engine/cc_knobs.tsv") }.first { it.exists() }
        var seen = 0
        for (line in tsv.readLines()) {
            if (line.startsWith("#") || line.isBlank()) continue
            val f = line.split("\t")
            if (f.size != 7) continue
            seen++
            val name = if (f[1].startsWith("pacing-gain-")) "pacing-gains" else f[1]
            val key = ProfileKeys.byId["${f[0]}.$name"]
            assertTrue("no key for ${f[0]} ${f[1]}", key != null)
            assertNull(key!!.id, key.defaultValue) // nothing preset: unset keeps the protocol's own
            assertTrue(key.id, key.protocolValue != null)
            val lo = f[5].toDouble()
            val hi = f[6].toDouble()
            when (val k = key.kind) {
                is Kind.Dec -> assertEquals(key.id, lo..hi, k.range)
                is Kind.Decs -> assertEquals(key.id, 8 to (lo..hi), k.count to k.range)
                is Kind.Num -> assertEquals(key.id, lo.toInt()..hi.toInt(), k.range)
                Kind.Bool -> assertEquals(key.id, 0.0 to 1.0, lo to hi)
                else -> assertTrue("${key.id}: unexpected kind", false)
            }
        }
        assertEquals(83, seen)
        assertEquals(41, ProfileKeys.keys("BBR2").size)
        assertEquals(28, ProfileKeys.keys("BBR").size)
    }

    @Test
    fun bbrNumbersReachTheEngineOnlyWhenSet() {
        fun cc(text: String) = EngineSettings.from(ProfileValues.of(text), relayed = false).ccValues
        assertEquals(emptyMap<String, Double>(), cc("[Engine]\ncongestion = bbr2\n"))
        val set = cc("[BBR2]\nloss-threshold = 10\npacing-gains = 1.5, 0.75, 1, 1, 1.1, 1, 1, 1\n" +
            "extra-ack-in-startup = false\n[BBR]\ncwnd-gain = 3\n")
        assertEquals(10.0, set.getValue("bbr2.loss-threshold"), 0.0)
        assertEquals(1.5, set.getValue("bbr2.pacing-gain-1"), 0.0)
        assertEquals(1.0, set.getValue("bbr2.pacing-gain-8"), 0.0)
        assertEquals(0.0, set.getValue("bbr2.extra-ack-in-startup"), 0.0)
        assertEquals(3.0, set.getValue("bbr.cwnd-gain"), 0.0)
        assertEquals(11, set.size)
        // sent anyway: the engine (cc_knobs.tsv) refuses it and keeps the protocol's, and the log says so
        assertEquals(mapOf("bbr2.loss-threshold" to 200.0), cc("[BBR2]\nloss-threshold = 200\n"))
    }

    @Test
    fun bbrNumbersAreChecked() {
        val p = ProfileCodec.parse("[BBR2]\nloss-threshold = 200\npacing-gains = 1, 2\nstartup-gain = fast\n")
        assertEquals(listOf(3, 4), p.diagnostics.filter { it.isError }.map { it.line })
        // outside the engine's own range: kept, with a plain word that the engine won't take it
        assertEquals(
            listOf(2 to "loss-threshold: 200 is outside the 0-100 the engine takes, so it keeps the protocol's value (the log says refused)."),
            p.diagnostics.filter { !it.isError }.map { it.line to it.message },
        )
        assertNull(ProfileKey("BBR2", "x", Kind.Dec(0.1..10.0), null, "").problem("2.885"))
    }

    @Test
    fun pastingAProfileWithoutBbrNumbersKeepsThisPhones() {
        val local = "[BBR2]\nloss-threshold = 12\n[BBR]\ncwnd-gain = 3\n"
        val kept = ProfileCodec.parse(ProfileCodec.pasteKeepingLocal("[Engine]\nscheduler = minrtt\n", local)).values
        assertEquals("12", kept["bbr2.loss-threshold"])
        assertEquals("3", kept["bbr.cwnd-gain"])
    }

    @Test
    fun theTemplateListsTheProtocolsNumbers() {
        val t = ProfileCodec.template()
        assertTrue(t.contains("[BBR2]\n"))
        assertTrue(t.contains("# loss-threshold = 2\n"))
        assertTrue(t.contains("# pacing-gains = 1.25, 0.75, 1, 1, 1.1, 1, 1, 1\n"))
    }

    @Test
    fun modeAndSizeAreChecked() {
        val p = ProfileCodec.parse("[Engine]\nmode = turbo\nfaxe-mtu = 100\ntun-mtu = 800\n")
        // only the mode is refused: a small faxe-mtu or a tun-mtu the engine can't take is a note
        assertEquals(listOf(true to 2, false to 3, false to 4), p.diagnostics.map { it.isError to it.line })
        fun e(extra: String) = EngineSettings.from(ProfileValues.of("[Engine]\n$extra\n"), relayed = false)
        assertEquals(0, e("tun-mtu = 800").tunMtu) // the engine's default, never a refused start
        assertEquals(0, e("tun-mtu = 9500").tunMtu)
        assertEquals(0, e("path-mtu = 800").pathMtu)
        assertEquals(9000, e("tun-mtu = 9000").tunMtu)
        assertEquals(9000, e("path-mtu = 9000").pathMtu)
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
            "general.location", "general.sni", "general.dns-server", "general.dns-boost", "general.ipv6", "general.kill-switch", "general.go-direct-after",
            "general.include-all-networks", "general.exclude-local-networks", "general.exclude-apns",
            "general.exclude-cellular-services", "general.exclude-device-communication", "general.enforce-routes",
            "general.disconnect-on-sleep", "general.auto-reconnect", "general.reconnect-interval", "general.on-demand",
            "general.pause-on-wifi", "general.pause-on-cellular", "general.log-level",
            "engine.mode", "engine.faxe-mtu", "engine.scheduler", "engine.server-scheduler", "engine.congestion", "engine.bbr2-fast-convergence",
            "engine.bbr2-rttvar-compensation", "engine.copy-to-every-line", "engine.reorder", "engine.reorder-ports",
            "engine.reorder-profile", "engine.reorder-max-wait-ms", "engine.tcp-lane", "engine.tcp-lane-mode",
            "engine.tcp-lane-max-flows", "engine.tcp-lane-idle-timeout", "engine.reinjection",
            "engine.download-limit-mbps", "engine.multipath", "engine.path-mtu", "engine.pmtud", "engine.tun-mtu",
            "engine.upload-queue", "engine.upload-fair-queue-kb", "engine.hold-limit", "engine.dead-after", "engine.memory-guard",
            "engine.upload-limit-mbps", "engine.follow-percent", "engine.follow-window-ms", "engine.follow-start-mbps",
            "engine.upload-burst-kb",
            "lines.wifi", "lines.capped-gateways", "lines.cellular", "lines.borrow", "lines.borrowed-lines", "lines.borrowed-lag-limit-ms", "lines.share", "lines.team-key",
            "lines.device-name", "lines.peers",
            "bbr2.startup-gain", "bbr2.startup-cwnd-gain", "bbr2.startup-gain-on-loss", "bbr2.startup-loss-events",
            "bbr2.full-growth", "bbr2.full-rounds", "bbr2.drain-gain", "bbr2.cwnd-gain", "bbr2.pacing-gains",
            "bbr2.probe-up-gain", "bbr2.probe-wait-ms", "bbr2.probe-wait-random-ms", "bbr2.probe-max-rounds",
            "bbr2.probe-random-rounds", "bbr2.probe-reno-gain", "bbr2.loss-threshold", "bbr2.loss-backoff",
            "bbr2.headroom", "bbr2.refill-and-increase", "bbr2.min-rtt-window-ms", "bbr2.probe-rtt-every-ms",
            "bbr2.probe-rtt-ms", "bbr2.probe-rtt-gain", "bbr2.initial-cwnd", "bbr2.min-cwnd", "bbr2.extra-ack-gain",
            "bbr2.extra-ack-max-ms", "bbr2.extra-ack-rounds", "bbr2.extra-ack-rounds-startup",
            "bbr2.extra-ack-in-startup", "bbr2.ack-epoch-reset", "bbr2.pacing-margin", "bbr2.max-rtt-rounds",
            "bbr2.rtt-comp-startup", "bbr2.rtt-comp", "bbr2.rtt-comp-cwnd", "bbr2.fast-conv-rounds",
            "bbr2.fast-conv-random-rounds", "bbr2.fast-conv-rtt", "bbr2.fast-conv-jitter-us", "bbr2.fast-conv-again",
            "bbr.startup-gain", "bbr.startup-cwnd-gain", "bbr.slow-startup-on-loss", "bbr.startup-gain-on-loss",
            "bbr.full-growth", "bbr.full-rounds", "bbr.drain-gain", "bbr.cwnd-gain", "bbr.pacing-gains",
            "bbr.bw-window-rounds", "bbr.min-rtt-window-ms", "bbr.probe-rtt-every-ms", "bbr.probe-rtt-ms",
            "bbr.probe-rtt-gain", "bbr.initial-rtt-ms", "bbr.initial-cwnd", "bbr.min-cwnd", "bbr.extra-ack-gain",
            "bbr.extra-ack-max-ms", "bbr.extra-ack-rounds", "bbr.extra-ack-rounds-startup",
            "bbr.extra-ack-in-startup", "bbr.ack-epoch-reset", "bbr.pacing-margin", "bbr.max-rtt-rounds",
            "bbr.rtt-comp-startup", "bbr.rtt-comp", "bbr.rtt-comp-cwnd",
        )
        for (id in iphoneKeys) assertTrue(id, ProfileKeys.byId.containsKey(id))
        // + skip-apps, share-wifi, both-sims, pause-on-calls, keep-screen-on, tun-reader and thread-priority
        assertEquals(iphoneKeys.size + 7, ProfileKeys.all.size)
    }

    private fun engine(text: String) = EngineSettings.from(ProfileValues.of(text), relayed = false)

    @Test
    fun theTunIsReadOnTheEngineThreadUnlessTheProfileSaysSdk() {
        val key = ProfileKeys.byId.getValue("engine.tun-reader")
        assertEquals(Platform.ANDROID, key.platform)
        assertTrue(engine("").tunOnEngineThread)
        assertTrue(engine("[Engine]\ntun-reader = engine\n").tunOnEngineThread)
        assertFalse(engine("[Engine]\ntun-reader = sdk\n").tunOnEngineThread)
        assertTrue(key.problem("threads") != null)
    }

    @Test
    fun theEngineThreadsPriorityIsLeftAloneUnlessSet() {
        val key = ProfileKeys.byId.getValue("engine.thread-priority")
        assertEquals(Platform.ANDROID, key.platform)
        assertNull(key.defaultValue)
        assertNull(engine("").threadPriority)
        assertEquals(-10, engine("[Engine]\nthread-priority = -10\n").threadPriority)
        assertEquals(19, engine("[Engine]\nthread-priority = 19\n").threadPriority)
        assertNull(key.problem("-20"))
        assertNull(key.problem("0"))
        assertTrue(key.problem("high") != null)
        assertNull(key.problem("-21")) // unusual: Linux keeps it in -20 to 19, and the log says what it got
        assertEquals("-40 is outside the usual -20-19. Using it anyway.", key.unusual("-40"))
        assertEquals(-40, engine("[Engine]\nthread-priority = -40\n").threadPriority)
    }

    @Test
    fun pastingAnIPhoneProfileKeepsThisPhonesTunReaderAndPriority() {
        val local = "[Engine]\ntun-reader = sdk\nthread-priority = -8\n"
        val kept = ProfileCodec.parse(ProfileCodec.pasteKeepingLocal(iphone, local)).values
        assertEquals("sdk", kept["engine.tun-reader"])
        assertEquals("-8", kept["engine.thread-priority"])
    }

    @Test
    fun theTunnelShowsASiteNameOnlyForAKeyedServerLink() {
        val key = ProfileKeys.byId.getValue("general.sni")
        assertNull(key.problem("www.google.com"))
        assertNull(key.problem(""))
        assertTrue(key.problem("203.0.113.5") != null)
        assertTrue(key.problem("-bad-.com") != null && key.problem("a..com") != null)
        val named = ProfileValues(ProfileCodec.parse("[General]\nsni = WWW.Google.com\n").values)
        assertEquals("www.google.com", tunnelSiteName("pin", named))
        assertNull(tunnelSiteName("", named)) // no key to check the server by
        assertEquals("www.google.com", tunnelSiteName("pin", ProfileValues(emptyMap()))) // the default
        assertNull(tunnelSiteName("pin", ProfileValues(ProfileCodec.parse("[General]\nsni =\n").values))) // sni = (empty)
    }
}
