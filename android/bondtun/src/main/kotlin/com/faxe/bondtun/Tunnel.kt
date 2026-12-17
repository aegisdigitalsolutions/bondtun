// Connect, disconnect, reconnect, and the live numbers the Home screen shows.
package com.faxe.bondtun

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.SystemClock
import com.faxe.bondtun.profile.DnsWire
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileValues
import com.faxe.bondtun.profile.WifiCap
import com.mqvpn.sdk.core.MqvpnManager
import com.mqvpn.sdk.core.model.MqvpnState
import com.mqvpn.sdk.core.model.PathInfo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Inet4Address

/** One line (lane) of the bond, as it is right now. */
data class LaneLive(
    val handle: Long,
    val name: String,
    val isCellular: Boolean,
    val status: Int,
    val rttMs: Long,
    val downBps: Double,
    val upBps: Double,
    val rxBytes: Long,
    val txBytes: Long,
) {
    val statusText: String
        get() = when (status) {
            0 -> "Starting"
            1 -> "Active"
            2 -> "Weak"
            3 -> "Standby"
            else -> "Closed"
        }
}

data class Live(
    val downBps: Double = 0.0,
    val upBps: Double = 0.0,
    /** Packets lost in the last 10 seconds, percent. */
    val lossPct: Double = 0.0,
    val rttMs: Int = 0,
    val sent: Long = 0,
    val recv: Long = 0,
    val lost: Long = 0,
    val rxBytes: Long = 0,
    val txBytes: Long = 0,
    val lanes: List<LaneLive> = emptyList(),
)

object Tunnel {
    private lateinit var manager: MqvpnManager
    private lateinit var app: Context
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    /** For the app's other long-lived parts (SuperNetwork). */
    val appScope: CoroutineScope get() = scope

    val state: StateFlow<MqvpnState> get() = manager.vpnState

    private val liveState = MutableStateFlow(Live())
    val live: StateFlow<Live> = liveState.asStateFlow()

    private val messageState = MutableStateFlow<String?>(null)
    /** A short note for the Home screen (why connecting did not start, what is happening). */
    val message: StateFlow<String?> = messageState.asStateFlow()

    private val busyState = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = busyState.asStateFlow()

    private val appliedState = MutableStateFlow<String?>(null)
    /** The settings the running tunnel was started with (see [settingsKey]). */
    val applied: StateFlow<String?> = appliedState.asStateFlow()

    fun init(context: Context) {
        app = context.applicationContext
        manager = MqvpnManager(app)
        scope.launch { sample() }
        scope.launch { ConfigStore.config.collect { applyIfRunning() } }
        watchCappedWifi()
        scope.launch { WifiCap.look.collect { applyIfRunning() } }
        scope.launch {
            var lending: String? = null
            ProfileStore.profile.collect { p ->
                applyIfRunning()
                // a new team key, name or share setting restarts line sharing
                val now = lendingKey(p.values)
                if (lending != null && now != lending) ShareService.sync(app)
                lending = now
            }
        }
    }

    /**
     * wifi = auto: watch the Wi-Fi's router address and LAN name; on a capped
     * one (capped-gateways, or an AT&T router's attlocal.net) the Wi-Fi is a
     * lane only, and a running tunnel reconnects without its Wi-Fi line.
     */
    private fun watchCappedWifi() {
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return
        // whose internet each Wi-Fi is (AT&T or not), asked once per network
        val owners = java.util.concurrent.ConcurrentHashMap<Network, Boolean>()
        val asking = java.util.concurrent.ConcurrentHashMap<Network, Long>()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) {
                val gws = lp.routes.filter { it.isDefaultRoute }.mapNotNull { it.gateway }
                    .filterIsInstance<Inet4Address>().mapNotNull { it.hostAddress }
                val owner = owners[network]
                val capped = owner == true || WifiCap.matches(gws, lp.domains, ProfileStore.values.cappedGateways)
                val look = WifiCap.Look(capped, gws.firstOrNull())
                if (WifiCap.update(look)) {
                    EventLog.add("Wi-Fi router ${look.gateway ?: "-"}${lp.domains?.let { " ($it)" } ?: ""}: " +
                        if (capped) "capped, a lane only with wifi = auto" else "a line")
                }
                val now = SystemClock.elapsedRealtime()
                if (owner == null && now - (asking[network] ?: 0L) > 30_000) {
                    asking[network] = now
                    scope.launch(Dispatchers.IO) {
                        val asn = runCatching { wifiOwner(network) }.getOrNull()
                        if (asn != null) {
                            owners[network] = asn in DnsWire.cappedAsns
                            EventLog.add("Wi-Fi network AS$asn" + if (asn in DnsWire.cappedAsns) ": AT&T, capped" else "")
                            onLinkPropertiesChanged(network, cm.getLinkProperties(network) ?: return@launch)
                        }
                    }
                }
            }

            override fun onLost(network: Network) {
                owners.remove(network)
                asking.remove(network)
                WifiCap.update(WifiCap.Look())
            }
        }
        cm.registerNetworkCallback(
            NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), cb,
        )
    }

    /** The AS number of whoever runs [network]'s internet: two DNS questions sent out of it. */
    private fun wifiOwner(network: Network): Int? {
        fun ask(server: String, name: String, type: Int): List<ByteArray> {
            java.net.DatagramSocket().use { s ->
                network.bindSocket(s)
                s.soTimeout = 2000
                val id = (1..0xFFFF).random()
                val q = DnsWire.query(id, name, type)
                val to = java.net.InetSocketAddress(java.net.InetAddress.getByName(server), 53)
                repeat(2) {
                    s.send(java.net.DatagramPacket(q, q.size, to))
                    val buf = ByteArray(1500)
                    val p = java.net.DatagramPacket(buf, buf.size)
                    val got = runCatching { s.receive(p) }.isSuccess
                    if (got) {
                        val a = DnsWire.answers(buf.copyOf(p.length), id, type)
                        if (a.isNotEmpty()) return a
                    }
                }
            }
            return emptyList()
        }
        val ip = ask("208.67.222.222", "myip.opendns.com", DnsWire.TYPE_A).firstNotNullOfOrNull { DnsWire.ipv4(it) } ?: return null
        val name = DnsWire.asnName(ip) ?: return null
        return ask("1.1.1.1", name, DnsWire.TYPE_TXT).firstNotNullOfOrNull { DnsWire.asn(DnsWire.txt(it)) }
    }

    private fun lendingKey(p: ProfileValues): String =
        listOf(p.canShare, p.teamKey, p.deviceName, p.shareWifi).joinToString("|")

    /** Set (or clear, with null) the note under the Connect button. */
    fun note(text: String?) {
        messageState.value = text
    }

    /** Non-null: Android has to ask the user first (launch it, then call [connect]). */
    fun permissionIntent(): Intent? = manager.prepareVpn()

    val isOn: Boolean
        get() = when (manager.vpnState.value) {
            is MqvpnState.Connected, is MqvpnState.Connecting, is MqvpnState.Reconnecting -> true
            else -> false
        }

    /**
     * The one switch, after Android allowed the VPN: share this phone's lines
     * (when a team key is set) and bond its own traffic.
     */
    fun turnOn(ctx: Context) {
        EventLog.add("Switch: on")
        VoiceLine.reset()
        ConfigStore.update { it.copy(on = true) }
        ShareService.sync(ctx)
        connect()
    }

    /** The one switch off: stop bonding and stop sharing. */
    fun turnOff(ctx: Context) {
        EventLog.add("Switch: off")
        ConfigStore.update { it.copy(on = false) }
        ShareService.sync(ctx)
        disconnect()
    }

    fun connect() {
        if (busyState.value) return
        scope.launch {
            busyState.value = true
            try {
                start()
            } finally {
                busyState.value = false
            }
        }
    }

    fun disconnect() {
        applyJob?.cancel()
        TestMode.clear()
        messageState.value = null
        appliedState.value = null
        manager.disconnect()
    }

    /** Restart the tunnel with the current settings, if it is running. */
    fun reconnect(note: String) {
        if (!isOn || busyState.value) return
        scope.launch {
            busyState.value = true
            try {
                messageState.value = note
                manager.disconnect()
                withTimeoutOrNull(6000) {
                    manager.vpnState.first { it is MqvpnState.Disconnected || it is MqvpnState.Error }
                }
                delay(600) // let the old service finish before the new one starts
                start()
            } finally {
                busyState.value = false
            }
        }
    }

    private suspend fun start() {
        TestMode.clear() // a connect starts from the profile
        val before = ConfigStore.config.value
        val exit = before.currentExit
        if (exit == null) {
            EventLog.add("Connect: no exit server yet")
            messageState.value = "Add your exit server in Location first."
            return
        }
        messageState.value = "Starting the tunnel…"
        val profile = ProfileStore.values
        val cfg = engineConfig(exit, profile)
        EventLog.add(
            "Connect: ${exit.name} (${exit.host}:${exit.port}${if (exit.relayed) ", via your server" else ""}), " +
                "${if (cfg.faxeMtu > 0) "Faxe Tun ${cfg.faxeMtu}" else "Bond Tun"}, " +
                "Wi-Fi ${profile.string(K.wifi)}, cellular ${profile.string(K.cellular)}, " +
                "scheduler ${profile.string(K.scheduler)}, path-mtu ${profile.string(K.pathMTU)}, " +
                "TCP lane ${if (cfg.hybridEnabled) "on" else "off"}, hold-limit ${profile.string(K.holdLimit)} MB, " +
                "dead-after ${if (cfg.deadAfterMs > 0) "${cfg.deadAfterMs / 1000} s" else "120 s (engine)"}, " +
                "upload limit ${if (cfg.uploadLimitBps > 0) "${cfg.uploadLimitBps / 1_000_000} Mbit/s" else "none"}, " +
                "follow ${if (cfg.followPercent > 0) "${cfg.followPercent}%" else "off"}, " +
                "${if (cfg.ccValues.isEmpty()) "BBR numbers: the protocol's" else "${cfg.ccValues.size} BBR numbers set"}, " +
                "tun-reader ${if (cfg.tunOnEngineThread) "engine" else "sdk"}, " +
                "thread-priority ${cfg.enginePriority ?: "Android's"}, " +
                "${profile.skipApps.size} apps skip",
        )
        try {
            manager.connect(cfg, BondtunVpnService::class.java)
            appliedState.value = settingsKey(before, profile)
            EventLog.add("Connect: tunnel service asked to start")
        } catch (e: Exception) {
            EventLog.add("Connect: could not start the tunnel service: ${e.javaClass.simpleName}: ${e.message}")
            messageState.value = "Could not start: ${e.message ?: e.javaClass.simpleName}"
        }
    }

    /** Profile settings only line sharing uses: changing them restarts sharing, not the tunnel. */
    private val lendingOnly = setOf(K.share, K.shareWifi, K.teamKey, K.deviceName)

    /** The parts of the settings the tunnel uses; when they change, a reconnect applies them. */
    fun settingsKey(c: AppConfig, p: ProfileValues): String =
        ConfigStore.json.encodeToString(
            AppConfig.serializer(),
            AppConfig(on = true, exits = listOfNotNull(c.currentExit?.copy(name = "", flag = ""))),
        ) + "|" + p.values.filterKeys { it !in lendingOnly }.toSortedMap() + "|" + p.boostPorts +
            // wifi = auto: joining or leaving a capped Wi-Fi changes the lines
            "|lane=" + p.wifiLane + "|voice-line-off=" + VoiceLine.tripped

    private var applyJob: Job? = null

    /**
     * Changes apply on their own: while connected, a change the tunnel uses
     * reconnects it once the edits settle, so what the screens show is always
     * what is running.
     */
    fun applyIfRunning() {
        val applied = appliedState.value ?: return
        if (!isOn || currentKey() == applied) return
        applyJob?.cancel()
        applyJob = scope.launch {
            delay(1500)
            while (busyState.value) delay(200)
            if (isOn && currentKey() != appliedState.value) {
                reconnect("Applying your changes…")
            }
        }
    }

    private fun currentKey(): String = settingsKey(ConfigStore.config.value, ProfileStore.values)

    private suspend fun sample() {
        var lastT = SystemClock.elapsedRealtime()
        var lastPaths = emptyMap<Long, PathInfo>()
        var lastRx = -1L
        var lastTx = -1L
        val window = ArrayDeque<Pair<Long, Long>>() // (sent, lost) once a second
        while (true) {
            delay(1000)
            val now = SystemClock.elapsedRealtime()
            val dt = (now - lastT).coerceAtLeast(1) / 1000.0
            lastT = now
            val st = manager.vpnState.value
            if (st !is MqvpnState.Connected && st !is MqvpnState.Reconnecting && st !is MqvpnState.Connecting) {
                if (liveState.value != Live()) liveState.value = Live()
                lastPaths = emptyMap()
                lastRx = -1
                lastTx = -1
                window.clear()
                continue
            }
            val stats = manager.stats.value
            val paths = manager.paths.value
            // the capped Wi-Fi as a voice-only line: named so, and watched (VoiceLine.kt)
            val voiceOnly = ProfileStore.values.wifiLane && !VoiceLine.tripped
            val voicePath = if (voiceOnly) paths.firstOrNull { it.iface.startsWith("wifi") } else null
            if (VoiceLine.check(now, voicePath?.let { it.bytesRx + it.bytesTx })) {
                EventLog.add("Voice line: the AT&T Wi-Fi carried over 30 MB in a minute, so the server isn't keeping it to calls (update it). The line is off until you turn Bondtun off and on.")
                applyIfRunning()
            }
            val lanes = paths.map { p ->
                val prev = lastPaths[p.handle]
                LaneLive(
                    handle = p.handle,
                    name = if (p === voicePath) "Wi-Fi · calls" else laneName(p.iface),
                    isCellular = p.iface.startsWith("cell"),
                    status = p.status,
                    rttMs = p.srttMs,
                    downBps = if (prev == null) 0.0 else (p.bytesRx - prev.bytesRx).coerceAtLeast(0) * 8 / dt,
                    upBps = if (prev == null) 0.0 else (p.bytesTx - prev.bytesTx).coerceAtLeast(0) * 8 / dt,
                    rxBytes = p.bytesRx,
                    txBytes = p.bytesTx,
                )
            }.sortedBy { it.name }
            window.addLast(stats.dgramSent to stats.dgramLost)
            while (window.size > 11) window.removeFirst()
            val first = window.first()
            val dSent = stats.dgramSent - first.first
            val dLost = stats.dgramLost - first.second
            liveState.value = Live(
                downBps = if (lastRx < 0) 0.0 else (stats.bytesRx - lastRx).coerceAtLeast(0) * 8 / dt,
                upBps = if (lastTx < 0) 0.0 else (stats.bytesTx - lastTx).coerceAtLeast(0) * 8 / dt,
                lossPct = if (dSent > 0) dLost.coerceAtLeast(0) * 100.0 / dSent else 0.0,
                rttMs = stats.srttMs,
                sent = stats.dgramSent,
                recv = stats.dgramRecv,
                lost = stats.dgramLost,
                rxBytes = stats.bytesRx,
                txBytes = stats.bytesTx,
                lanes = lanes,
            )
            lastPaths = paths.associateBy { it.handle }
            lastRx = stats.bytesRx
            lastTx = stats.bytesTx
        }
    }

    /** "wifi-123" -> "Wi-Fi", "cellular-456" -> "Cellular". */
    fun laneName(iface: String): String = when {
        iface.startsWith("wifi") -> "Wi-Fi"
        iface.startsWith("cell") -> "Cellular"
        iface.startsWith("eth") -> "Ethernet"
        iface.startsWith("blue") -> "Bluetooth"
        else -> iface
    }
}
