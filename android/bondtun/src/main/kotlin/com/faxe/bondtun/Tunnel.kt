// Connect, disconnect, reconnect, and the live numbers the Home screen shows.
package com.faxe.bondtun

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import com.mqvpn.sdk.core.MqvpnManager
import com.mqvpn.sdk.core.model.MqvpnState
import com.mqvpn.sdk.core.model.PathInfo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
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
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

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
        manager = MqvpnManager(context.applicationContext)
        scope.launch { sample() }
    }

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
        EventLog.add("Disconnect tapped")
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
        val before = ConfigStore.config.value
        val exit = before.currentExit
        if (exit == null) {
            EventLog.add("Connect: no exit server yet")
            messageState.value = "Add your exit server in Location first."
            return
        }
        messageState.value = "Starting the tunnel…"
        val resolved = if (before.mode == Mode.SECURITY) emptyList() else resolveDirect(before.directDomains())
        ConfigStore.update { it.copy(resolvedDirect = resolved) }
        val cfg = ConfigStore.config.value
        EventLog.add(
            "Connect: ${exit.host}:${exit.port}, ${cfg.mode.title} mode, " +
                "Wi-Fi ${if (cfg.lines.wifi) "on" else "off"}, cellular ${if (cfg.lines.cellular) "on" else "off"}, " +
                "${cfg.skipApps.size} apps skip, ${resolved.size} looked-up direct addresses",
        )
        try {
            manager.connect(cfg.engineConfig(exit), BondtunVpnService::class.java)
            appliedState.value = settingsKey(cfg)
            EventLog.add("Connect: tunnel service asked to start")
        } catch (e: Exception) {
            EventLog.add("Connect: could not start the tunnel service: ${e.javaClass.simpleName}: ${e.message}")
            messageState.value = "Could not start: ${e.message ?: e.javaClass.simpleName}"
        }
    }

    /** The parts of the settings the tunnel uses; when they change, a reconnect applies them. */
    fun settingsKey(c: AppConfig): String = ConfigStore.json.encodeToString(
        AppConfig.serializer(),
        c.copy(
            exits = listOfNotNull(c.currentExit),
            activeExit = null,
            lines = LinesConfig(wifi = c.lines.wifi, cellular = c.lines.cellular),
            resolvedDirect = emptyList(),
        ),
    )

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
            val lanes = paths.map { p ->
                val prev = lastPaths[p.handle]
                LaneLive(
                    handle = p.handle,
                    name = laneName(p.iface),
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
