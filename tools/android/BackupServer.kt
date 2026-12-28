// Bondtun (tools/android-patches.sh 11, copied into the engine's SDK).
package com.mqvpn.sdk.core.backup

import android.os.Parcelable
import android.os.SystemClock
import android.util.Log
import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.parcelize.Parcelize
import kotlinx.serialization.Serializable
import java.net.InetAddress

/** One server the tunnel can use. Empty [siteName]: the host's own name; empty [pin]: none. */
@Parcelize
@Serializable
data class ServerChoice(
    val host: String,
    val port: Int,
    val siteName: String = "",
    val key: String,
    val pin: String = "",
) : Parcelable

/**
 * When to go to the other server: the same rule as the iPhone's
 * ios/Shared/BackupServer.swift. Times in ms; one thread.
 */
class ServerSwitch {
    var onBackup = false
        private set
    private var waitingSince: Long? = null
    private var waitMs = FIRST_WAIT_MS
    private val refused = HashSet<Boolean>() // by onBackup

    /** The other server hasn't turned this phone away since the last connection. */
    val canSwitch: Boolean get() = !onBackup !in refused

    /**
     * Once a second. [waiting]: no connection, starting or reconnecting;
     * [hasLine]: this phone has a line up (without one, no server answers).
     * True: time to try the other server.
     */
    fun isDue(nowMs: Long, waiting: Boolean, hasLine: Boolean): Boolean {
        if (!waiting) {
            waitingSince = null
            waitMs = FIRST_WAIT_MS
            refused.clear()
            return false
        }
        if (!hasLine) {
            waitingSince = null
            return false
        }
        val since = waitingSince
        if (since == null) {
            waitingSince = nowMs
            return false
        }
        return canSwitch && nowMs >= since + waitMs
    }

    /** The server in use turned this phone away (its key or certificate is wrong): not tried again before the next connection. */
    fun wasRefused() {
        refused += onBackup
    }

    /** The tunnel is now trying the other server. */
    fun switched(nowMs: Long) {
        if (waitingSince != null) waitMs = minOf(waitMs * 2, MAX_WAIT_MS)
        onBackup = !onBackup
        waitingSince = nowMs
    }

    companion object {
        /** How long a server gets to answer: 5 s of it on each line, so several are tried first. */
        const val FIRST_WAIT_MS = 20_000L
        /** With both down the two take turns, less and less often. */
        const val MAX_WAIT_MS = 60_000L
    }
}

/** For the app: whether the running tunnel went to the backup server by itself. */
object Backup {
    private val state = MutableStateFlow(false)
    val inUse: StateFlow<Boolean> = state.asStateFlow()

    internal fun set(onBackup: Boolean) {
        state.value = onBackup
    }
}

/**
 * Runs [ServerSwitch] for one session, made only while the switch is on
 * (profile auto-switch) and there is a backup server. The engine moves to the
 * other server on the lines it has (engine-patches.sh 20), so the VPN service
 * stays up throughout. Everything but the name lookups is on the engine thread.
 */
internal class ServerSwitching(
    private val executor: MqvpnExecutor,
    private val tunnel: MqvpnTunnel,
    main: ServerChoice,
    backup: ServerChoice,
    /** Starting or reconnecting. */
    private val waiting: () -> Boolean,
    /** Neither server will have this phone: end the session with this error. */
    private val giveUp: (Int) -> Unit,
    private val log: (level: Int, message: String) -> Unit,
) {
    private val servers = listOf(main, backup)
    private val addresses = arrayOfNulls<ByteArray>(2)
    private val switch = ServerSwitch()
    private var closed = false

    fun start(scope: CoroutineScope) {
        scope.launch(Dispatchers.IO) {
            try {
                // Looked up now, while names still resolve: once a server is
                // down, so is the DNS behind it.
                val found = arrayOfNulls<ByteArray>(2)
                var seconds = 0
                while (isActive) {
                    if (seconds++ % LOOKUP_EVERY_S == 0) {
                        for (i in 0..1) if (found[i] == null) found[i] = lookUp(servers[i].host)
                    }
                    if (!executor.call { round(found) }) return@launch
                    delay(1000)
                }
            } catch (e: ExecutorStoppedException) {
                // the session is over
            }
        }
    }

    private fun lookUp(host: String): ByteArray? = try {
        InetAddress.getByName(host).address
    } catch (e: Exception) {
        Log.w(TAG, "a server's address can't be found yet", e)
        null
    }

    // ---- engine thread ----

    /** False: the session is over. */
    private fun round(found: Array<ByteArray?>): Boolean {
        if (closed) return false
        for (i in 0..1) addresses[i] = found[i]
        val line = tunnel.getPaths().any { it.status != PATH_CLOSED }
        if (switch.isDue(SystemClock.elapsedRealtime(), waiting(), line)) go()
        return true
    }

    /** Never from an engine callback. False: not now, nothing changed. */
    private fun go(): Boolean {
        val to = if (switch.onBackup) 0 else 1
        val address = addresses[to] ?: return false
        if (closed || tunnel.switchServer(servers[to], address) != 0) return false
        switch.switched(SystemClock.elapsedRealtime())
        Backup.set(switch.onBackup)
        log(1, "no answer: trying the ${if (switch.onBackup) "backup" else "main"} server")
        return true
    }

    /**
     * The server in use won't have this phone (its key or certificate is
     * wrong), which ends a session. True: there is another one to try, so not
     * this time. Called inside an engine callback, so the switch comes after it.
     */
    fun turnedAway(errorCode: Int): Boolean {
        if (closed || errorCode == ERR_ENGINE || !switch.canSwitch || addresses[if (switch.onBackup) 0 else 1] == null) return false
        switch.wasRefused()
        executor.enqueue { if (!closed && !go()) giveUp(errorCode) }
        return true
    }

    fun close() {
        closed = true
        Backup.set(false)
    }

    private companion object {
        const val TAG = "BondtunBackup"
        const val LOOKUP_EVERY_S = 10
        const val PATH_CLOSED = 4
        /** MQVPN_ERR_ENGINE: this phone's own trouble, not the server's. */
        const val ERR_ENGINE = -3
    }
}
