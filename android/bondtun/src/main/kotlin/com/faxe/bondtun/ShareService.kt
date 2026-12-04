// Lends this phone's lines to the iPhones and iPad running Bondtun: they send
// datagrams to UDP 4600 here, and the lender (Go, core/lender.go) forwards
// them out of the line they asked for, pinned with Network.bindSocket.
package com.faxe.bondtun

import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.PowerManager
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
)

data class ShareStatus(
    val running: Boolean = false,
    val error: String? = null,
    val haveCell: Boolean = false,
    val haveWifi: Boolean = false,
    val stats: LenderStats = LenderStats(),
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
        scope.launch {
            while (isActive) {
                publish()
                delay(2000)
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
        val lines = ConfigStore.config.value.lines
        if (!lines.share || lines.teamKey.isBlank()) {
            stopSelf()
            return START_NOT_STICKY
        }
        val key = lines.teamKey.trim() + "\n" + lines.deviceName.trim()
        if (lender == null || key != lenderKey) {
            lender?.close()
            lender = null
            try {
                lender = Mobile.startLender(
                    "0.0.0.0:$PORT", lines.teamKey.trim(), lines.deviceName.trim().ifEmpty { "Android" }, host,
                )
                lenderKey = key
                status.value = status.value.copy(running = true, error = null)
                EventLog.add("Sharing: listening on UDP $PORT as ${lines.deviceName.trim()}")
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
        status.value = ShareStatus()
        super.onDestroy()
    }

    /** Called by the lender (Go) for every forwarded flow. */
    private val host = object : LenderHost {
        override fun bind(fd: Long, uplink: Long): Boolean {
            val n = (if (uplink == 0L) cell else wifi) ?: return false
            return try {
                // fromFd duplicates the descriptor; binding the duplicate binds the socket
                ParcelFileDescriptor.fromFd(fd.toInt()).use { n.bindSocket(it.fileDescriptor) }
                true
            } catch (e: Exception) {
                false
            }
        }

        override fun uplinks(): Long {
            val lines = ConfigStore.config.value.lines
            var mask = 0L
            if (lines.shareCellular && cell != null) mask = mask or 1L
            if (lines.shareWifi && wifi != null) mask = mask or 2L
            return mask
        }
    }

    private fun watchNetworks() {
        val cm = cm ?: return
        // requestNetwork keeps cellular data up even while Wi-Fi is connected.
        val cellCb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                cell = network
            }

            override fun onLost(network: Network) {
                if (network == cell) cell = null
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
                wifi = network
            }

            override fun onLost(network: Network) {
                if (network == wifi) wifi = null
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

    private fun publish() {
        val l = lender
        val stats = l?.let {
            runCatching { ConfigStore.json.decodeFromString(LenderStats.serializer(), it.statsJson()) }.getOrNull()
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
        private val status = MutableStateFlow(ShareStatus())
        val state: StateFlow<ShareStatus> = status.asStateFlow()

        /** Start or stop sharing to match the settings. */
        fun sync(ctx: Context) {
            val lines = ConfigStore.config.value.lines
            val intent = Intent(ctx, ShareService::class.java)
            if (lines.share && lines.teamKey.isNotBlank()) {
                ctx.startForegroundService(intent)
            } else {
                ctx.stopService(intent)
            }
        }
    }
}
