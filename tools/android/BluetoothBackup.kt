// Bondtun (tools/android-patches.sh 10, copied into the engine's SDK).
package com.mqvpn.sdk.core.standby

import android.os.SystemClock
import android.util.Log
import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.core.internal.PathManager
import com.mqvpn.sdk.network.NetworkEvent
import com.mqvpn.sdk.network.NetworkMonitor
import com.mqvpn.sdk.network.NetworkPath
import com.mqvpn.sdk.network.PathType
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Keeps Bluetooth internet out of the tunnel until every other line is dead
 * ([StandbyLine] decides), then hands it to the [paths] like any network, and
 * takes it back once another line works. One per session, only with [Lines]
 * bluetooth = backup.
 */
internal class BluetoothBackup(
    private val executor: MqvpnExecutor,
    private val tunnel: MqvpnTunnel,
    private val monitor: NetworkMonitor,
    private val paths: PathManager,
    private val log: (level: Int, message: String) -> Unit,
) {
    private val policy = StandbyLine() // engine thread
    private val lock = Mutex()
    private var bluetooth: NetworkPath? = null // under lock: the Bluetooth internet there is

    /** A network came or went. Only Bluetooth is held back; the rest goes straight to the [paths]. */
    suspend fun handleEvent(event: NetworkEvent) {
        val path = when (event) {
            is NetworkEvent.Available -> event.path
            is NetworkEvent.Lost -> event.path
        }
        if (path.type != PathType.BLUETOOTH) return paths.handleEvent(event)
        lock.withLock {
            if (event is NetworkEvent.Available) {
                bluetooth = path // the next round adds it, if it is needed
            } else {
                if (bluetooth?.network == path.network) bluetooth = null
                paths.handleEvent(event)
            }
        }
    }

    fun start(scope: CoroutineScope) {
        scope.launch(Dispatchers.IO) {
            while (isActive) {
                try {
                    // never cancelled half way: a socket always has an owner
                    withContext(NonCancellable) { round() }
                } catch (e: ExecutorStoppedException) {
                    return@launch
                } catch (e: Exception) {
                    Log.w(TAG, "bluetooth backup: this round failed", e)
                }
                delay(1000)
            }
        }
    }

    private class Look(val wanted: Boolean, val up: Boolean, val renew: List<NetworkPath>)

    /** Once a second, from an IO thread. */
    private suspend fun round() = lock.withLock {
        val bt = bluetooth
        val look = executor.call { look(bt) }
        for (path in look.renew) {
            log(1, "bluetooth backup: opening ${path.name} again")
            paths.handleEvent(NetworkEvent.Lost(path))
            paths.handleEvent(NetworkEvent.Available(path))
        }
        if (bt == null || look.wanted == look.up) return@withLock
        if (look.wanted) {
            log(1, "bluetooth backup: no other line works, using Bluetooth")
            paths.handleEvent(NetworkEvent.Available(bt))
        } else {
            log(1, "bluetooth backup: another line works again, Bluetooth is off")
            paths.handleEvent(NetworkEvent.Lost(bt))
        }
    }

    /** Engine thread. */
    private fun look(bt: NetworkPath?): Look {
        val mine = monitor.activeNetworks.values.filter { it.type != PathType.BLUETOOTH }
        val held = mine.mapNotNull { p -> paths.handleOf(p.network)?.let { it to p } }.toMap()
        // a removed line stays listed as closed for a while: only one still held counts as given up
        val standby = bt?.let { paths.handleOf(it.network) }
        val others = tunnel.getPaths().filter { it.handle != standby && (it.status != CLOSED || it.handle in held) }
            .map { StandbyLine.Line(it.handle, it.bytesTx, it.bytesRx, closed = it.status == CLOSED) }
        val was = policy.on
        val renew = policy.look(SystemClock.elapsedRealtime(), others).mapNotNull { held[it] }
        if (policy.on != was && bt == null) {
            Log.i(TAG, if (policy.on) "no line works, and there is no Bluetooth internet" else "a line works again")
        }
        return Look(policy.on, standby != null, renew)
    }

    companion object {
        private const val TAG = "BluetoothBackup"
        /** MQVPN_PATH_CLOSED */
        private const val CLOSED = 4
    }
}
