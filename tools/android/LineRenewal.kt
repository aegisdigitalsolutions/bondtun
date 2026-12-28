// Bondtun (tools/android-patches.sh 10, copied into the engine's SDK).
package com.mqvpn.sdk.core.bluetooth

import android.net.Network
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
import kotlinx.coroutines.withContext

/**
 * With Bluetooth internet up the tunnel never goes down as a whole, and only
 * that would give a line the engine closed (after minutes without an answer) a
 * new start. So this opens such a line again: one closed for 30 s though its
 * network is still there. The same rule as the iPhone's
 * ios/Shared/BluetoothLine.swift.
 */
class LineRenewal {
    private var closedSince = mapOf<Long, Long>()

    /** One look at the lines closed though their network is there; returns those to open again. */
    fun look(nowMs: Long, closed: List<Long>): List<Long> {
        val since = closed.associateWith { closedSince[it] ?: nowMs }
        val due = closed.filter { nowMs - since.getValue(it) >= RENEW_MS }
        closedSince = since + due.associateWith { nowMs }
        return due
    }

    companion object {
        const val RENEW_MS = 30_000L
    }
}

/**
 * Runs [LineRenewal] while there is Bluetooth internet, and keeps that line out
 * while the phone at its other end already lends its cellular ([covered],
 * BorrowedLines): both would be one SIM. One per session.
 */
internal class BluetoothCompanion(
    private val executor: MqvpnExecutor,
    private val tunnel: MqvpnTunnel,
    private val monitor: NetworkMonitor,
    private val paths: PathManager,
    /** Engine thread. */
    private val covered: (Network) -> Boolean,
    private val log: (level: Int, message: String) -> Unit,
) {
    private val renewal = LineRenewal() // engine thread
    private var held = emptySet<Network>() // Bluetooth kept out; engine thread

    fun start(scope: CoroutineScope) {
        scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(1000)
                try {
                    // never cancelled half way: a socket always has an owner
                    withContext(NonCancellable) { round() }
                } catch (e: ExecutorStoppedException) {
                    return@launch
                } catch (e: Exception) {
                    Log.w(TAG, "this round failed", e)
                }
            }
        }
    }

    private suspend fun round() {
        val (out, back) = executor.call { hold() }
        for (path in out) {
            log(1, "${path.name}: that phone's cellular is already borrowed, no second line on it")
            paths.handleEvent(NetworkEvent.Lost(path))
        }
        for (path in back) {
            log(1, "${path.name}: its line is allowed again")
            paths.handleEvent(NetworkEvent.Available(path))
        }
        for (path in executor.call { look() }) {
            log(1, "${path.name} was given up on: opening it again")
            paths.handleEvent(NetworkEvent.Lost(path))
            paths.handleEvent(NetworkEvent.Available(path))
        }
    }

    /** The Bluetooth lines to take out and to put back now. Never this phone's only line. Engine thread. */
    private fun hold(): Pair<List<NetworkPath>, List<NetworkPath>> {
        val there = monitor.activeNetworks.values.toList()
        val other = there.any { it.type != PathType.BLUETOOTH && paths.handleOf(it.network) != null }
        val bluetooth = there.filter { it.type == PathType.BLUETOOTH }
        val cover = if (other) bluetooth.filter { covered(it.network) } else emptyList()
        val before = held
        held = cover.map { it.network }.toSet()
        return cover.filter { paths.handleOf(it.network) != null } to
            bluetooth.filter { it.network in before && it.network !in held && paths.handleOf(it.network) == null }
    }

    /** Engine thread. */
    private fun look() = monitor.activeNetworks.values
        .mapNotNull { p -> paths.handleOf(p.network)?.let { it to p } }.toMap()
        .let { bound ->
            // a removed line stays listed as closed for a while: only one still bound was given up on
            val closed = tunnel.getPaths().filter { it.status == CLOSED && it.handle in bound }.map { it.handle }
            val bluetooth = this.held.isNotEmpty() || bound.values.any { it.type == PathType.BLUETOOTH }
            renewal.look(SystemClock.elapsedRealtime(), if (bluetooth) closed else emptyList()).map { bound.getValue(it) }
        }

    companion object {
        private const val TAG = "BluetoothCompanion"
        /** MQVPN_PATH_CLOSED */
        private const val CLOSED = 4
    }
}
