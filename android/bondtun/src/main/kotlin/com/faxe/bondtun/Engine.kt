// The engine configuration (from this phone's profile) and the server links it reads.
package com.faxe.bondtun

import android.net.InetAddresses
import android.net.Uri
import com.faxe.bondtun.profile.EngineSettings
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileValues
import com.faxe.bondtun.profile.tunnelSiteName
import com.mqvpn.sdk.core.backup.ServerChoice
import com.mqvpn.sdk.core.borrow.LineRole
import com.mqvpn.sdk.core.borrow.LinkPicks
import com.mqvpn.sdk.core.model.MqvpnConfig
import java.net.InetAddress

object Cidr {
    /** "1.2.3.4" -> "1.2.3.4/32"; null when it is not an address or a range. */
    fun normalize(s: String): String? {
        val parts = s.trim().split("/", limit = 2)
        val host = parts[0]
        if (host.isEmpty() || !InetAddresses.isNumericAddress(host)) return null
        val max = if (host.contains(':')) 128 else 32
        val prefix = if (parts.size == 2) (parts[1].trim().toIntOrNull() ?: return null) else max
        if (prefix !in 0..max) return null
        return "$host/$prefix"
    }

    fun parse(s: String): Pair<InetAddress, Int>? {
        val n = normalize(s) ?: return null
        val host = n.substringBefore('/')
        val prefix = n.substringAfter('/').toInt()
        return InetAddresses.parseNumericAddress(host) to prefix
    }
}

/** Private and link-local ranges: printers, casting, this phone's hotspot. */
val LOCAL_RANGES = listOf(
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10",
)


object ServerLink {
    /** Links copied out of a terminal arrive with quotes, spaces and line breaks. */
    private fun squash(raw: String): String =
        raw.filterNot { it.isWhitespace() || it == '"' || it == '\'' || it == '`' || it == '<' || it == '>' }

    /**
     * One mqvpn://host:port?key=…&pin=… link. Bondtun's server also adds
     * name=, flag= and relay=1 (a country it reaches through another VPN).
     */
    fun parse(raw: String): Exit? {
        val s = squash(raw)
        val at = s.indexOf("mqvpn://")
        if (at < 0) return null
        val uri = runCatching { Uri.parse(s.substring(at).trimEnd(',', ';')) }.getOrNull() ?: return null
        val host = uri.host?.takeIf { it.isNotEmpty() } ?: return null
        // Decode once and keep '+' as '+', like the engine's own parser
        // (getQueryParameter would turn a '+' in a key into a space).
        val query = (uri.encodedQuery ?: "").split('&').mapNotNull { part ->
            val eq = part.indexOf('=')
            if (eq <= 0) null else part.substring(0, eq) to Uri.decode(part.substring(eq + 1))
        }.toMap()
        fun value(name: String): String? = query[name]?.takeIf { it.isNotBlank() }
        val key = value("key") ?: return null
        val port = if (uri.port in 1..65535) uri.port else 443
        return Exit(
            name = value("name") ?: host,
            flag = value("flag") ?: "🌐",
            host = host,
            port = port,
            key = key,
            pin = value("pin").orEmpty(),
            relayed = value("relay") == "1",
        )
    }

    /** Every link in a pasted block (the server prints one per location). */
    fun parseAll(raw: String): List<Exit> =
        squash(raw).split("mqvpn://").drop(1).filter { it.isNotEmpty() }.mapNotNull { parse("mqvpn://$it") }
}

/**
 * The tunnel's configuration for [exit], from this phone's profile, read the
 * same way the iPhone reads its own (profile/ProfileCodec.kt EngineSettings).
 * Profiles made from the S26's earlier setup give exactly what it ran before:
 * both lines from the first packet, each connection and call on one line, DNS
 * on every line at once, no TCP lane. [backup]: where to go when [exit] doesn't
 * answer, used only while the profile's auto-switch is on.
 */
fun engineConfig(exit: Exit, profile: ProfileValues, picks: LinkPicks = LinkPicks(), backup: Exit? = null): MqvpnConfig {
    val e = EngineSettings.from(profile, relayed = exit.relayed)
    // a main line picked in Links goes before the profile's scheduler and wifi/cellular
    val picked = picks.main != null
    fun on(line: String, profile: Boolean) = when (picks.role(line)) {
        LineRole.MAIN -> true
        LineRole.BACKUP -> profile || line == picks.backup
        LineRole.OFF -> false
        LineRole.TOGETHER -> profile
    }
    fun waits(line: String, profile: Boolean) = if (picked) picks.role(line) == LineRole.BACKUP else profile
    return MqvpnConfig(
        serverAddress = exit.host.trim(),
        serverPort = exit.port,
        authKey = exit.key,
        serverPin = exit.pin.trim().ifEmpty { null },
        tlsServerName = tunnelSiteName(exit.pin, profile),
        multipathEnabled = e.multipath,
        scheduler = if (picked) MqvpnConfig.Scheduler.FAILOVER else when (e.scheduler) {
            "wlb" -> MqvpnConfig.Scheduler.WLB
            "minrtt" -> MqvpnConfig.Scheduler.MIN_RTT
            "failover" -> MqvpnConfig.Scheduler.FAILOVER
            "backup-fec" -> MqvpnConfig.Scheduler.BACKUP_FEC
            else -> MqvpnConfig.Scheduler.WLB_UDP_PIN
        },
        // the exit server allows it (AllowClientScheduler), so downloads follow the same plan
        requestServerScheduler = e.requestServerScheduler,
        cc = when (e.congestion) {
            1 -> MqvpnConfig.CongestionControl.BBR
            2 -> MqvpnConfig.CongestionControl.CUBIC
            3 -> MqvpnConfig.CongestionControl.NONE
            else -> MqvpnConfig.CongestionControl.BBR2
        },
        logLevel = when (e.logLevel) {
            0 -> MqvpnConfig.LogLevel.DEBUG
            1 -> MqvpnConfig.LogLevel.INFO
            3 -> MqvpnConfig.LogLevel.ERROR
            else -> MqvpnConfig.LogLevel.WARN // only errors and problems unless asked
        },
        reconnect = e.reconnect,
        reconnectIntervalSec = e.reconnectIntervalSec,
        killSwitch = false,
        dnsServers = e.dns,
        reorderEnabled = e.reorderEnabled,
        reorderProfile = if (e.reorderFiberLte) MqvpnConfig.ReorderProfile.FIBER_LTE else MqvpnConfig.ReorderProfile.CELLULAR_BOND,
        reorderPorts = e.reorderPorts,
        redundantEnabled = e.redundantEnabled,
        redundantPorts = e.redundantPorts,
        hybridEnabled = e.tcpLane,
        hybridTcpMode = when (e.tcpLaneMode) {
            0 -> MqvpnConfig.HybridTcpMode.STREAM
            1 -> MqvpnConfig.HybridTcpMode.RAW
            else -> MqvpnConfig.HybridTcpMode.AUTO
        },
        pathMtu = e.pathMtu,
        pmtud = e.pmtud,
        wifiPathEnabled = on(LinkPicks.WIFI, e.wifi),
        cellularPathEnabled = on(LinkPicks.CELLULAR, e.cellular),
        ethernetPathEnabled = true,
        // with a backup line picked in Links, only the picked lines are used
        bluetoothPathEnabled = profile.bluetooth && picks.usesOtherLines,
        wifiPathBackup = waits(LinkPicks.WIFI, e.wifiBackup),
        cellularPathBackup = waits(LinkPicks.CELLULAR, e.cellularBackup),
        ethernetPathBackup = picked,
        bluetoothPathBackup = true, // an extra line for uploads (tools/engine-patches.sh 15)
        // engine settings the stock SDK leaves out (tools/android-patches.sh)
        tunMtu = e.tunMtu,
        bbr2FastConvergence = e.bbr2FastConvergence,
        bbr2RttvarCompensation = e.bbr2RttvarCompensation,
        reorderMaxWaitMs = e.reorderMaxWaitMs,
        hybridMaxFlows = if (e.tcpLane) e.tcpLaneMaxFlows else 0,
        hybridIdleTimeoutSec = if (e.tcpLane) e.tcpLaneIdleSec else 0,
        reinjection = e.reinjection,
        recvRateLimit = e.recvRateLimit,
        uploadQueuePackets = e.uploadQueuePackets,
        uploadFairQueueBytes = e.uploadFairQueueBytes,
        faxeMtu = e.faxeMtu,
        holdPackets = e.holdPackets,
        deadAfterMs = e.deadAfterMs,
        callLine = e.callLine,
        rescueUploads = e.rescueUploads,
        thinConfirmations = e.thinConfirmations,
        ccValues = e.ccValues,
        uploadLimitBps = e.uploadLimitBps,
        followPercent = e.followPercent,
        followWindowMs = e.followWindowMs,
        followStartBps = e.followStartBps,
        uploadBurstBytes = e.uploadBurstBytes,
        tunOnEngineThread = e.tunOnEngineThread,
        enginePriority = e.threadPriority,
        // [Lines] borrow-cellular: an iPhone's cellular as one more line
        borrowTeamKey = profile.borrowTeamKey,
        borrowedLagLimitMs = profile.borrowedLagLimitMs,
        // the backup server, for a tunnel that reconnects
        backupServer = backup?.takeIf { profile.bool(K.autoSwitch) && e.reconnect }?.let {
            ServerChoice(it.host.trim(), it.port, tunnelSiteName(it.pin, profile).orEmpty(), it.key, it.pin.trim())
        },
    )
}
