// Bondtun (tools/android-patches.sh 9, copied into the engine's SDK).
package com.mqvpn.sdk.core.borrow

import android.os.SystemClock
import android.util.Log
import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.native_.NativeBridge
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.NetworkInterface

/**
 * Bonds the cellular of the iPhones and iPads that lend it ([Lines]
 * borrow-cellular), one engine path each, next to this phone's own lines
 * (PathManager). Asks the addresses the app gives in [lenders] whether they
 * share, on the lenders' port, and leaves every decision to [BorrowPolicy].
 *
 * One per session, made only when the switch is on. The sockets are opened on
 * an IO thread and tied to no network: only [protect]ed, so Android sends them
 * to the local network the lender is on. Everything else, [lines] included,
 * runs on the engine thread. It adds to a tunnel that is up and never holds
 * one up: whatever goes wrong here is logged and the phone's own lines go on.
 */
internal class BorrowedLines(
    private val executor: MqvpnExecutor,
    private val tunnel: MqvpnTunnel,
    private val token: ByteArray,
    lagLimitMs: Int,
    /** Borrowed lines wait until this phone's own fail (scheduler failover). */
    private val backup: Boolean,
    private val protect: (Int) -> Boolean,
    /** PathManager.checkReleased: ends the session on ledger corruption. */
    private val checkReleased: (Int, String) -> Unit,
    private val log: (level: Int, message: String) -> Unit,
) {
    private class Line(val handle: Long, val fd: Int, val label: String) {
        var helloMs = SystemClock.uptimeMillis() // adding it said the first one
    }

    private class Wanted(val address: String, val label: String)

    private val policy = BorrowPolicy(lagLimitMs, SystemClock.uptimeMillis())
    private val lines = LinkedHashMap<String, Line>() // the lender's address -> its line
    private var asked = emptySet<String>()
    private var probeFd = -1
    private var closed = false

    fun start(scope: CoroutineScope) {
        scope.launch(Dispatchers.IO) {
            log(1, "borrowing: looking for devices that share their cellular")
            while (isActive) {
                try {
                    // never cancelled half way: a socket always has an owner
                    if (!withContext(NonCancellable) { round() }) return@launch
                } catch (e: ExecutorStoppedException) {
                    return@launch
                } catch (e: Exception) {
                    Log.w(TAG, "borrowing: this round failed", e)
                }
                delay(1000)
            }
        }
    }

    /** Once a second, from an IO thread. False: the session is over. */
    private suspend fun round(): Boolean {
        if (!executor.call { closed || probeFd >= 0 }) {
            open { fd -> if (closed || probeFd >= 0) false else true.also { probeFd = fd } }
        }
        val targets = BorrowPolicy.targets(lenders(), ownAddresses())
        val wanted = executor.call { if (closed) null else tick(targets) } ?: return false
        for (w in wanted) open { fd -> !closed && add(w, fd) }
        return true
    }

    /** A protected socket for [take] (engine thread), closed again when it doesn't take it. */
    private suspend fun open(take: (Int) -> Boolean) {
        val fd = NativeBridge.relaySocket()
        if (fd < 0) return
        var taken = false
        try {
            // unprotected, it would go into the tunnel and never reach the lender
            taken = protect(fd) && executor.call { take(fd) }
        } finally {
            if (!taken) NativeBridge.closeFd(fd)
        }
    }

    // ---- engine thread ----

    /** Looks after the lines there are; the ones to add now come back. */
    private fun tick(targets: List<String>): List<Wanted> {
        val now = SystemClock.uptimeMillis()
        if (lines.isNotEmpty()) {
            val paths = tunnel.getPaths()
            for ((address, line) in lines.entries.toList()) {
                val st = tunnel.relayStatus(line.handle)
                if (st == null) {
                    drop(address, "the engine let it go")
                    policy.rest(address, now)
                    continue
                }
                val health = LineHealth(
                    lastStatus = st[0].toInt(),
                    ackedAgoMs = st[1],
                    refusedMs = st[2].toInt(),
                    srttMs = paths.firstOrNull { it.handle == line.handle }?.srttMs?.toInt() ?: 0,
                    bestOtherMs = paths.filter { it.handle != line.handle && it.status in CARRYING && it.srttMs > 0 }
                        .minOfOrNull { it.srttMs.toInt() },
                )
                val why = policy.check(address, now, health)
                if (why != null) {
                    drop(address, why)
                } else if (now - line.helloMs >= HELLO_MS) {
                    line.helloMs = now
                    tunnel.relayHello(line.handle)
                }
            }
        }
        // a line is only added to a tunnel that is up; one that is reconnecting is left alone
        if (probeFd < 0 || tunnel.getState() != STATE_ESTABLISHED) return emptyList()
        if (policy.probeDue(now)) {
            asked = targets.toSet()
            for (ip in targets) NativeBridge.relayProbe(probeFd, BorrowPolicy.bytes(ip) ?: continue, token)
        }
        val wanted = mutableListOf<Wanted>()
        while (true) {
            val o = NativeBridge.relayReadOffer(probeFd) ?: break
            val address = (0..3).joinToString(".") { (o[it].toInt() and 255).toString() }
            if (address !in asked || wanted.any { it.address == address }) continue
            val name = String(o, 5, o.size - 5, Charsets.UTF_8)
            val label = policy.offer(address, name, o[4].toInt(), now) ?: continue
            if (wanted.none { it.label == label }) wanted += Wanted(address, label)
        }
        return wanted
    }

    private fun add(w: Wanted, fd: Int): Boolean {
        val now = SystemClock.uptimeMillis()
        val ip = BorrowPolicy.bytes(w.address) ?: return false
        val handle = tunnel.addRelayPath(fd, w.label, ip, token, backup)
        if (handle < 0) {
            policy.rest(w.address, now)
            log(2, "borrowing: ${w.label} at ${w.address} could not be added")
            return false
        }
        lines[w.address] = Line(handle, fd, w.label)
        policy.added(w.address, w.label, now)
        log(1, "borrowing: added ${w.label} (${w.address})")
        return true
    }

    private fun drop(address: String, why: String) {
        val line = lines.remove(address) ?: return
        policy.removed(address)
        log(1, "borrowing: dropped ${line.label}: $why")
        // as PathManager drops one of the phone's own: remove, close, released
        tunnel.removePath(line.handle)
        NativeBridge.closeFd(line.fd)
        checkReleased(tunnel.pathReleased(line.handle), line.label)
    }

    /** The reactor found this line's socket closed behind us (PathManager.handleBadFd). False: not a borrowed line. */
    fun handleBadFd(handle: Long): Boolean {
        val (address, line) = lines.entries.firstOrNull { it.value.handle == handle } ?: return false
        lines.remove(address)
        policy.removed(address)
        policy.rest(address, SystemClock.uptimeMillis())
        log(2, "borrowing: dropped ${line.label}: its socket was closed")
        // the number may be another socket's by now: not closed
        tunnel.removePath(handle)
        checkReleased(tunnel.pathReleased(handle), line.label)
        return true
    }

    /** With the session, after tunnel.destroy(): the sockets are ours to close. */
    fun close() {
        closed = true
        for (line in lines.values) NativeBridge.closeFd(line.fd)
        lines.clear()
        if (probeFd >= 0) NativeBridge.closeFd(probeFd)
        probeFd = -1
    }

    companion object {
        private const val TAG = "BorrowedLines"
        private const val HELLO_MS = 2000L
        /** MQVPN_STATE_ESTABLISHED */
        private const val STATE_ESTABLISHED = 4
        /** MQVPN_PATH_ACTIVE, MQVPN_PATH_DEGRADED */
        private val CARRYING = 1..2

        /** Local addresses of the devices that may lend, given by the app (Tunnel.kt). Called from an IO thread. */
        @Volatile var lenders: () -> List<String> = { emptyList() }

        /** This phone's own addresses: its own lender must never be borrowed from. */
        private fun ownAddresses(): Set<String> =
            NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
                .flatMap { it.inetAddresses.toList() }
                .mapNotNull { it.hostAddress }
                .toSet()
    }
}

/** The app's side of [BorrowedLines]. */
object Borrowing {
    /** Where to look: the local addresses of your devices that share, asked for every second while borrowing. */
    fun lookAt(addresses: () -> List<String>) {
        BorrowedLines.lenders = addresses
    }
}
