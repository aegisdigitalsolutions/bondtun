// Connect, disconnect, reconnect, and the live numbers the Home screen shows.
package com.faxe.bondtun

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileValues
import com.mqvpn.sdk.core.MqvpnManager
import com.mqvpn.sdk.core.backup.Backup
import com.mqvpn.sdk.core.borrow.BorrowPolicy
import com.mqvpn.sdk.core.borrow.Borrowing
import com.mqvpn.sdk.core.borrow.LinkPicks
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

/** One line (lane) of the bond, as it is right now. */
data class LaneLive(
    val handle: Long,
    val name: String,
    val isCellular: Boolean,
    /** Another device's cellular ([Lines] borrow-cellular), under that device's name. */
    val isBorrowed: Boolean = false,
    val status: Int,
    val rttMs: Long,
    val downBps: Double,
    val upBps: Double,
    val rxBytes: Long,
    val txBytes: Long,
) {
    val isBluetooth: Boolean get() = name == "Bluetooth"
    /** Bluetooth is a line in use too; its status only says that it is the extra one. */
    val inUse: Boolean get() = status == 1 || (status == 3 && isBluetooth)
    val statusText: String
        get() = when (status) {
            0 -> "Starting"
            1 -> "Active"
            2 -> "Weak"
            3 -> if (isBluetooth) "Extra" else "Standby"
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

    /** The tunnel went to the backup server by itself (profile auto-switch). */
    val onBackup: StateFlow<Boolean> get() = Backup.inUse

    /** The location the tunnel is using right now. */
    val exitInUse: Exit?
        get() = ConfigStore.config.value.let { c -> c.backup?.takeIf { Backup.inUse.value } ?: c.currentExit }

    fun init(context: Context) {
        app = context.applicationContext
        manager = MqvpnManager(app)
        LocalLinks.init(app)
        Links.init(app)
        Borrowing.lookAt(::lenderAddresses, { LocalLinks.lenders(lenderAddresses()) }, LocalLinks::kinds)
        scope.launch { sample() }
        scope.launch { ConfigStore.config.collect { applyIfRunning() } }
        scope.launch { Links.picks.collect { applyIfRunning() } }
        scope.launch {
            var lending: String? = null
            ProfileStore.profile.collect { p ->
                Borrowing.deviceName = p.values.deviceName
                applyIfRunning()
                // a new team key, name or share setting restarts line sharing
                val now = lendingKey(p.values)
                if (lending != null && now != lending) ShareService.sync(app)
                lending = now
            }
        }
    }

    /**
     * [Lines] borrow-cellular: where devices that share may be. The ones your
     * server lists as sharing, at their local addresses, and the ones using
     * this phone's lines right now (they are on its hotspot).
     */
    private fun lenderAddresses(): List<String> {
        val net = SuperNetwork.state.value
        return net.devices.filter { it.sharing && it.online && it.id != net.me }.flatMap { d -> d.lan.map { it.ip } } +
            ShareService.state.value.stats.devices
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
        val picks = Links.picks.value
        val cfg = engineConfig(exit, profile, picks, before.backup)
        EventLog.add(
            "Connect: ${exit.name} (${exit.host}:${exit.port}${if (exit.relayed) ", via your server" else ""}), " +
                "${if (cfg.faxeMtu > 0) "Faxe Tun ${cfg.faxeMtu}" else "Bond Tun"}, " +
                "${cfg.backupServer?.let { "switches to ${before.backup?.name} by itself, " } ?: ""}" +
                "Wi-Fi ${profile.string(K.wifi)}, cellular ${profile.string(K.cellular)}, " +
                (picks.main?.let { "main line $it, backup ${picks.backup ?: "any other"}, " } ?: "") +
                "scheduler ${profile.string(K.scheduler)}, path-mtu ${profile.string(K.pathMTU)}, " +
                "TCP lane ${if (cfg.hybridEnabled) "on" else "off"}, hold-limit ${profile.string(K.holdLimit)} MB, " +
                "dead-after ${if (cfg.deadAfterMs > 0) "${cfg.deadAfterMs / 1000} s" else "120 s (engine)"}, " +
                "calls on ${profile.string(K.callLine)}, " +
                "rescue uploads ${cfg.rescueUploads}, thin confirmations ${cfg.thinConfirmations}, " +
                "upload limit ${if (cfg.uploadLimitBps > 0) "${cfg.uploadLimitBps / 1_000_000} Mbit/s" else "none"}, " +
                "follow ${if (cfg.followPercent > 0) "${cfg.followPercent}%" else "off"}, " +
                "${if (cfg.ccValues.isEmpty()) "BBR numbers: the protocol's" else "${cfg.ccValues.size} BBR numbers set"}, " +
                "tun-reader ${if (cfg.tunOnEngineThread) "engine" else "sdk"}, " +
                "thread-priority ${cfg.enginePriority ?: "Android's"}, " +
                "${profile.skipApps.size} apps skip",
        )
        // [Lines] both-sims: the network watcher also bonds the other SIM's
        // restricted line (SimLines; tools/android-patches.sh section 8)
        com.mqvpn.sdk.network.NetworkMonitor.restrictedCellular = profile.bothSims
        try {
            manager.connect(cfg, BondtunVpnService::class.java)
            appliedState.value = settingsKey(before, profile, picks)
            EventLog.add("Connect: tunnel service asked to start")
        } catch (e: Exception) {
            EventLog.add("Connect: could not start the tunnel service: ${e.javaClass.simpleName}: ${e.message}")
            messageState.value = "Could not start: ${e.message ?: e.javaClass.simpleName}"
        }
    }

    /** Profile settings the tunnel doesn't use: line sharing's own (changing them restarts sharing), and the Wi-Fi Aware test's switch. */
    private val notTheTunnels = setOf(K.share, K.shareWifi, K.teamKey, K.deviceName, K.wifiAware)

    /** The parts of the settings the tunnel uses; when they change, a reconnect applies them. */
    // the team key is the tunnel's too while it borrows with it
    fun settingsKey(c: AppConfig, p: ProfileValues, picks: LinkPicks = LinkPicks()): String =
        ConfigStore.json.encodeToString(
            AppConfig.serializer(),
            AppConfig(on = true, exits = listOfNotNull(c.currentExit, c.backup?.takeIf { p.bool(K.autoSwitch) }).map { it.copy(name = "", flag = "") }),
        ) + "|" + p.values.filterKeys { it !in notTheTunnels }.toSortedMap() + "|" + p.boostPorts + "|" + p.borrowTeamKey +
            "|" + picks.main + "|" + picks.backup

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

    private fun currentKey(): String = settingsKey(ConfigStore.config.value, ProfileStore.values, Links.picks.value)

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
            // a borrowed line that left is gone, not a dead line of this phone's
            val lanes = paths.filterNot { it.status == 4 && BorrowPolicy.isBorrowed(it.iface) }.map { p ->
                val prev = lastPaths[p.handle]
                LaneLive(
                    handle = p.handle,
                    name = laneName(p.iface),
                    isCellular = p.iface.startsWith("cell") || BorrowPolicy.isBorrowed(p.iface),
                    isBorrowed = BorrowPolicy.isBorrowed(p.iface),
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

    /** "wifi-123" -> "Wi-Fi", "cellular-456" -> "Cellular"; a borrowed line keeps its name ("iPhone cell"). */
    fun laneName(iface: String): String = when {
        BorrowPolicy.isBorrowed(iface) -> iface
        iface.startsWith("wifi") -> "Wi-Fi"
        iface.startsWith("cell") -> "Cellular"
        iface.startsWith("eth") -> "Ethernet"
        iface.startsWith("blue") -> "Bluetooth"
        else -> iface
    }
}
