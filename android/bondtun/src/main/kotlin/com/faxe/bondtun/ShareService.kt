// Lends this phone's lines to the iPhones and iPad running Bondtun: they send
// datagrams to UDP 4600 here, and the lender (Go, core/lender.go) forwards
// them out of the line they asked for, pinned with Network.bindSocket.
package com.faxe.bondtun

import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.SystemClock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import mobile.Lender
import mobile.LenderHost
import mobile.Mobile

/** What the lender reports (Go: core.LenderStats). Up = sent by the borrowing devices. */
@Serializable
data class LenderStats(
    val addr: String = "",
    val name: String = "",
    val uplinks: Int = 0,
    val devices: List<String> = emptyList(),
    val flows: Int = 0,
    val cellUp: Long = 0,
    val cellDown: Long = 0,
    val wifiUp: Long = 0,
    val wifiDown: Long = 0,
    val refused: Long = 0,
    val borrowers: List<Borrower> = emptyList(),
)

/** A device using this phone's lines now, and its bytes since it was first seen (Go: core.LenderBorrower). [name] "": a version that doesn't say. */
@Serializable
data class Borrower(val name: String = "", val up: Long = 0, val down: Long = 0)

data class ShareStatus(
    val running: Boolean = false,
    val error: String? = null,
    val haveCell: Boolean = false,
    val haveWifi: Boolean = false,
    val stats: LenderStats = LenderStats(),
    /** What the devices using this phone's lines get and send now, bits per second. */
    val lentDownBps: Double = 0.0,
    val lentUpBps: Double = 0.0,
    /** The same for each of them, by name: down, up. */
    val borrowing: Map<String, Pair<Double, Double>> = emptyMap(),
    /** [Lines] pause-on-calls: this phone is on a call, so nothing is lent (CallPause.kt). */
    val pausedForCall: Boolean = false,
)

class ShareService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    @Volatile private var lender: Lender? = null
    private var lenderKey: String? = null
    private var cm: ConnectivityManager? = null
    private val callbacks = mutableListOf<ConnectivityManager.NetworkCallback>()
    @Volatile private var cell: Network? = null
    @Volatile private var wifi: Network? = null
    private var wakeLock: PowerManager.WakeLock? = null
    // Wi-Fi without naps while lending: Android honours it only while Bondtun
    // is open on screen ([Lines] keep-screen-on keeps it there, HubScreen.kt)
    private var wifiLock: WifiManager.WifiLock? = null
    // [Lines] pause-on-calls (CallPause.kt)
    private var audio: AudioManager? = null
    @Volatile private var callPaused = false
    private var wasInCall = false
    private var callEndedAt: Long? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        Notifications.ensureChannels(this)
        cm = getSystemService(ConnectivityManager::class.java)
        watchNetworks()
        wakeLock = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "bondtun:share")
            ?.apply {
                setReferenceCounted(false)
                acquire()
            }
        wifiLock = getSystemService(WifiManager::class.java)
            ?.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "bondtun:share")
            ?.apply {
                setReferenceCounted(false)
                acquire()
            }
        audio = getSystemService(AudioManager::class.java)
        // a direction set in the Links tab applies without restarting sharing
        scope.launch { Links.picks.collect { lender?.setBlocked(it.notLentTo) } }
        scope.launch {
            while (isActive) {
                publish()
                delay(2000)
            }
        }
        scope.launch {
            while (isActive) {
                checkCall()
                delay(1000)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Notifications.foreground(
            this, Notifications.SHARE_ID,
            Notifications.build(
                this, Notifications.SHARE_CHANNEL, "Sharing this phone's lines",
                "Your other Bondtun devices can bond its lines",
            ),
        )
        val config = ConfigStore.config.value
        val profile = ProfileStore.values
        if (!config.on || !profile.canShare) {
            stopSelf()
            return START_NOT_STICKY
        }
        val team = profile.teamKey.trim()
        val name = profile.deviceName.trim()
        val key = team + "\n" + name
        if (lender == null || key != lenderKey) {
            lender?.close()
            lender = null
            try {
                lender = Mobile.startLender("0.0.0.0:$PORT", team, name.ifEmpty { "Android" }, host)
                lender?.setBlocked(Links.picks.value.notLentTo)
                lenderKey = key
                status.value = status.value.copy(running = true, error = null)
                EventLog.add("Sharing: listening on UDP $PORT as $name")
            } catch (e: Exception) {
                lenderKey = null
                status.value = status.value.copy(running = false, error = e.message ?: "could not start")
                EventLog.add("Sharing: could not start: ${e.message}")
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        EventLog.add("Sharing: stopped")
        lender?.close()
        lender = null
        lenderKey = null
        scope.cancel()
        val cm = cm
        if (cm != null) {
            for (cb in callbacks) runCatching { cm.unregisterNetworkCallback(cb) }
        }
        callbacks.clear()
        cell = null
        wifi = null
        wakeLock?.let { if (it.isHeld) it.release() }
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
        status.value = ShareStatus()
        super.onDestroy()
    }

    /** Called by the lender (Go) for every forwarded flow. */
    private val host = object : LenderHost {
        override fun bind(fd: Long, uplink: Long): Boolean {
            if (callPaused) return false
            val n = (if (uplink == UPLINK_CELL) cell else wifi) ?: return false
            return try {
                // fromFd duplicates the descriptor; binding the duplicate binds the socket
                ParcelFileDescriptor.fromFd(fd.toInt()).use { n.bindSocket(it.fileDescriptor) }
                true
            } catch (e: Exception) {
                false
            }
        }

        override fun uplinks(): Long {
            if (callPaused) return 0L
            var mask = 0L
            if (cell != null) mask = mask or 1L
            if (ProfileStore.values.shareWifi && wifi != null) mask = mask or 2L
            return mask
        }
    }

    private fun watchNetworks() {
        val cm = cm ?: return
        // requestNetwork keeps cellular data up even while Wi-Fi is connected.
        val cellCb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (network != cell) {
                    cell = network
                    uplinkChanged(UPLINK_CELL, network)
                }
            }

            override fun onLost(network: Network) {
                if (network == cell) {
                    cell = null
                    uplinkChanged(UPLINK_CELL, null)
                }
            }
        }
        cm.requestNetwork(
            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build(),
            cellCb,
        )
        callbacks += cellCb

        val wifiCb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (network != wifi) {
                    wifi = network
                    uplinkChanged(UPLINK_WIFI, network)
                }
            }

            override fun onLost(network: Network) {
                if (network == wifi) {
                    wifi = null
                    uplinkChanged(UPLINK_WIFI, null)
                }
            }
        }
        cm.registerNetworkCallback(
            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build(),
            wifiCb,
        )
        callbacks += wifiCb
    }

    /**
     * The network behind an uplink changed (Android handed the phone a new
     * connection, after a drop say) or went away. A borrowed line's socket is
     * pinned to the network it was opened on, so the lender moves every line on
     * this uplink to the new network, or tells its device the line is down.
     */
    private fun uplinkChanged(uplink: Long, now: Network?) {
        val l = lender ?: return
        val moved = l.uplinkChanged(uplink)
        val what = if (uplink == UPLINK_CELL) "mobile data" else "Wi-Fi uplink"
        if (now == null) {
            EventLog.add("Sharing: $what lost; lines borrowed on it are down")
        } else if (moved > 0) {
            EventLog.add("Sharing: new $what connection; moved $moved borrowed line(s) to it")
        }
    }

    /**
     * Once a second: is this phone ringing or on a call? While it is (and for
     * a moment after), nothing is lent: every borrowed line is reported down,
     * so the devices using it move off, and they borrow it again once the
     * phone offers its lines after the call.
     */
    private fun checkCall() {
        val mode = audio?.mode ?: return
        val now = SystemClock.elapsedRealtime()
        val inCall = CallPause.inCall(mode)
        if (inCall) callEndedAt = null else if (wasInCall) callEndedAt = now
        wasInCall = inCall
        val pause = CallPause.paused(ProfileStore.values.pauseOnCalls, inCall, callEndedAt?.let { now - it })
        if (pause == callPaused) return
        callPaused = pause
        status.value = status.value.copy(pausedForCall = pause)
        if (pause) {
            EventLog.add("Sharing: paused for a call; borrowed lines are down until it ends")
            lender?.let {
                it.uplinkChanged(UPLINK_CELL)
                it.uplinkChanged(UPLINK_WIFI)
            }
        } else {
            EventLog.add("Sharing: the call ended; lending again")
        }
    }

    /** When the lent bytes were last counted: time, down, up. */
    private var lentAt = Triple(0L, 0L, 0L)
    private var borrowed = emptyMap<String, Borrower>()

    private fun publish() {
        val l = lender
        val stats = l?.let {
            runCatching { ConfigStore.json.decodeFromString(LenderStats.serializer(), it.statsJson()) }.getOrNull()
        }
        val now = SystemClock.elapsedRealtime()
        val down = stats?.let { it.cellDown + it.wifiDown } ?: 0
        val up = stats?.let { it.cellUp + it.wifiUp } ?: 0
        val (since, oldDown, oldUp) = lentAt
        // also called between the regular updates: too short to measure
        if (now - since >= 900) {
            val counted = since > 0 && down >= oldDown && up >= oldUp
            fun rate(new: Long, old: Long) = if (counted) (new - old) * 8000.0 / (now - since) else 0.0
            status.value = status.value.copy(
                lentDownBps = rate(down, oldDown),
                lentUpBps = rate(up, oldUp),
                borrowing = stats?.borrowers.orEmpty().associate { b ->
                    val had = borrowed[b.name]
                    val known = since > 0 && had != null && b.down >= had.down && b.up >= had.up
                    b.name to if (known && had != null) {
                        Pair((b.down - had.down) * 8000.0 / (now - since), (b.up - had.up) * 8000.0 / (now - since))
                    } else {
                        Pair(0.0, 0.0)
                    }
                },
            )
            borrowed = stats?.borrowers.orEmpty().associateBy { it.name }
            lentAt = Triple(now, down, up)
        }
        status.value = status.value.copy(
            running = l != null,
            haveCell = cell != null,
            haveWifi = wifi != null,
            stats = stats ?: LenderStats(),
        )
    }

    companion object {
        const val PORT = 4600
        /** Uplink numbers shared with the lender (Go: LendCell, LendWiFi). */
        private const val UPLINK_CELL = 0L
        private const val UPLINK_WIFI = 1L
        private val status = MutableStateFlow(ShareStatus())
        val state: StateFlow<ShareStatus> = status.asStateFlow()

        /** Start or stop sharing to match the switch and the profile (share, team key, name). */
        fun sync(ctx: Context) {
            val config = ConfigStore.config.value
            val intent = Intent(ctx, ShareService::class.java)
            if (config.on && ProfileStore.values.canShare) {
                ctx.startForegroundService(intent)
            } else {
                ctx.stopService(intent)
            }
        }
    }
}
