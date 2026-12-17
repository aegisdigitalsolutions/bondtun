// Bondtun (tools/android-patches.sh 7): the S26 bonds the lines your other
// devices lend, as the iPhone does (ios/Tunnel/RelayManager.swift). The app
// finds the lenders on the Wi-Fi and hands the SDK the list; this keeps one
// engine path per line: adds what is new, drops what went away, says hello
// to each lender every 2 s and drops a line its lender stopped carrying.
// Copied into the SDK's sdk-core module by the patch.
package com.mqvpn.sdk.core.internal

import android.os.SystemClock
import android.system.OsConstants
import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.core.model.BorrowedLine
import com.mqvpn.sdk.native_.NativeBridge
import com.mqvpn.sdk.network.PathBinder
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.InetAddress

/**
 * Engine thread, except [start] and [stop] (any thread) and the socket work
 * of an add, which runs on IO and hands the socket over on the engine thread.
 */
internal class BorrowedLines(
    private val executor: MqvpnExecutor,
    private val tunnel: MqvpnTunnel,
    private val scope: CoroutineScope,
    private val serverHost: String,
    private val serverPort: Int,
    /** (level, message): 1 info, 2 warning. */
    private val log: (Int, String) -> Unit,
    /** Ledger corruption (REACTOR_POISONED): the session must end. */
    private val onFatal: (String) -> Unit,
) {
    private class Slot(val line: BorrowedLine, val handle: Long, val fd: Int, val created: Long, var lastHello: Long)

    private val slots = HashMap<String, Slot>()
    private val adding = HashSet<String>()
    private val cooldown = HashMap<String, Long>()
    private var wanted: Map<String, BorrowedLine> = emptyMap()
    @Volatile private var target: ByteArray? = null
    @Volatile private var closed = false
    private var job: Job? = null

    fun start() {
        job = scope.launch(Dispatchers.IO) {
            while (isActive && !closed) {
                delay(TICK_MS)
                try {
                    executor.call { tick() }
                } catch (e: ExecutorStoppedException) {
                    break
                }
            }
        }
    }

    /** Stops the hellos and further adds; the paths go with the client. */
    fun stop() {
        closed = true
        job?.cancel()
    }

    /** The lines to bond now. Engine thread. */
    fun set(lines: List<BorrowedLine>) {
        if (closed) return
        wanted = lines.associateBy { it.key }
        for (k in slots.keys.toList()) if (k !in wanted) drop(k, "no longer offered", cool = false)
        addMissing()
    }

    private fun now() = SystemClock.elapsedRealtime()

    private fun addMissing() {
        if (closed) return
        val now = now()
        for ((k, line) in wanted) {
            if (k in slots || k in adding) continue
            if ((cooldown[k] ?: 0L) > now) continue
            // the same lender answering at a second address is the same line
            if (slots.values.any { it.line.label == line.label }) continue
            adding += k
            scope.launch(Dispatchers.IO) { add(k, line) }
        }
    }

    private suspend fun add(k: String, line: BorrowedLine) {
        val tgt = target ?: runCatching { InetAddress.getByName(serverHost).address }.getOrNull()?.also { target = it }
        val relay = runCatching { InetAddress.getByName(line.lender).address }.getOrNull()
        val fd = if (tgt == null || relay == null) -1
        else PathBinder.bindAndDetachUdp(line.network, line.lender, RELAY_PORT, null)
        val h = try {
            withContext(NonCancellable) {
                executor.call {
                    adding -= k
                    if (fd < 0) {
                        cooldown[k] = now() + COOLDOWN_MS
                        log(2, "borrowed line ${line.label}: no socket to ${line.lender} on the local network")
                        return@call -1L
                    }
                    if (closed || wanted[k] == null || k in slots) return@call -1L
                    val h = tunnel.addRelayPath(
                        fd, line.label, line.backup, relay!!, RELAY_PORT, tgt!!, serverPort, line.uplink, line.token,
                    )
                    if (h < 0) {
                        cooldown[k] = now() + COOLDOWN_MS
                        log(2, "borrowed line ${line.label}: the engine refused it ($h)")
                        return@call h
                    }
                    val now = now()
                    slots[k] = Slot(line, h, fd, now, now)
                    log(1, "borrowed line ${line.label} from ${line.lender} added (path $h)")
                    h
                }
            }
        } catch (e: ExecutorStoppedException) {
            null
        }
        if ((h == null || h < 0) && fd >= 0) closeFd(fd)
    }

    private fun tick() {
        if (closed) return
        val now = now()
        for ((k, s) in slots.toList()) {
            if (now - s.lastHello >= HELLO_MS) {
                tunnel.relayHello(s.handle)
                s.lastHello = now
            }
            // [ms since the lender last said the line is up (-1: never), last status, sent, received]
            val st = tunnel.relayStatus(s.handle) ?: continue
            val age = now - s.created
            when {
                st[1] == ACK_BADTOKEN -> drop(k, "wrong team key on ${s.line.lender}")
                st[1] == ACK_DOWN -> drop(k, "line not connected on the sharing device")
                age > ANSWER_MS && (st[0] < 0 || st[0] > ANSWER_MS) -> drop(k, "no answer from the sharing device")
            }
        }
        addMissing()
    }

    private fun drop(k: String, why: String, cool: Boolean = true) {
        val s = slots.remove(k) ?: return
        log(1, "borrowed line ${s.line.label} removed: $why")
        val rc = tunnel.removePath(s.handle)
        if (rc != 0) log(2, "borrowed line ${s.line.label}: removePath returned $rc")
        closeFd(s.fd)
        when (val r = tunnel.pathReleased(s.handle)) {
            0 -> {}
            NativeBridge.REACTOR_POISONED -> onFatal("borrowed line ${s.line.label}: ledger corruption (poisoned)")
            else -> log(2, "borrowed line ${s.line.label}: pathReleased returned $r")
        }
        if (cool) cooldown[k] = now() + COOLDOWN_MS
    }

    /** Closes every borrowed line's socket. Engine thread, AFTER tunnel.destroy(). */
    fun closeAllFds() {
        closed = true
        for (s in slots.values) closeFd(s.fd)
        slots.clear()
    }

    private fun closeFd(fd: Int) {
        val err = NativeBridge.closeFd(fd)
        if (err != 0) log(2, "borrowed line: close fd=$fd failed: ${OsConstants.errnoName(err) ?: err}")
    }

    companion object {
        const val RELAY_PORT = 4600 // BT_RELAY_PORT
        private const val TICK_MS = 1000L
        private const val HELLO_MS = 2000L
        private const val ANSWER_MS = 15_000L
        private const val COOLDOWN_MS = 20_000L
        private const val ACK_DOWN = 0L    // BT_ACK_DOWN
        private const val ACK_BADTOKEN = 2L // BT_ACK_BADTOKEN
    }
}
