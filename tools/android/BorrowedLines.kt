// Bondtun (tools/android-patches.sh 9, copied into the engine's SDK).
package com.mqvpn.sdk.core.borrow

import android.os.SystemClock
import android.util.Log
import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.native_.NativeBridge
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import android.net.Network
import android.os.ParcelFileDescriptor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.NetworkInterface

/**
 * Bonds the cellular of the iPhones and iPads that lend it ([Lines]
 * borrow-cellular), one engine path each, next to this phone's own lines
 * (PathManager). Asks the addresses the app gives in [lenders] whether they
 * share, on the lenders' port, and leaves every decision to [BorrowPolicy] and
 * the links switched on by hand ([LinkPicks]).
 *
 * One per session, made only when the switch is on. The sockets are opened on
 * an IO thread and [protect]ed. A lender on this phone's Wi-Fi or its own
 * hotspot is reached tied to no network, as Android routes it; one over
 * Bluetooth or a cable only with the socket tied to that [Link]. A device on
 * two links is one line, bonded once. Everything else, [lines] included,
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
    private class Line(val handle: Long, val fd: Int, val label: String, val device: String, val kind: LinkKind) {
        var helloMs = SystemClock.uptimeMillis() // adding it said the first one
    }

    /** Where a lender is: its address, on a link of its own or ([network] null) wherever Android routes it. */
    private class Wanted(
        val key: String,
        val address: String,
        val label: String,
        val network: Network?,
        val device: String,
        val kind: LinkKind,
    )

    /** A device that answered, for the Links tab. */
    private class Seen(val device: String, val kind: LinkKind, val shares: Boolean, val refusesUs: Boolean, val atMs: Long)

    private val policy = BorrowPolicy(lagLimitMs, SystemClock.uptimeMillis())
    private val lines = LinkedHashMap<String, Line>() // BorrowPolicy.key -> its line
    /** The search's sockets, one per link (null: Android's own routing), and who was asked on each. */
    private class Search(val fd: Int) {
        var asked = emptyMap<String, LinkKind>()
    }
    private val searches = HashMap<Network?, Search>()
    private val seen = HashMap<String, Seen>() // BorrowPolicy.key -> its last answer
    private var picks = Borrowing.picks
    private var name: String? = null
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
        val own = ownAddresses()
        val targets = LinkedHashMap<Network?, Map<String, LinkKind>>()
        targets[null] = kinds(null, BorrowPolicy.targets(lenders(), own))
        for (l in links()) targets[l.network] = kinds(l.network, BorrowPolicy.targets(l.addresses, own))
        val missing = executor.call {
            if (closed) null else {
                closeSearches { it !in targets }
                targets.keys.filter { it !in searches }
            }
        } ?: return false
        for (n in missing) open(n) { fd ->
            if (closed || n in searches) false else true.also { searches[n] = Search(fd) }
        }
        val wanted = executor.call { if (closed) null else tick(targets) } ?: return false
        for (w in wanted) open(w.network) { fd -> !closed && add(w, fd) }
        return true
    }

    /** A protected socket for [take] (engine thread), closed again when it doesn't take it. */
    private suspend fun open(network: Network?, take: (Int) -> Boolean) {
        val fd = NativeBridge.relaySocket()
        if (fd < 0) return
        var taken = false
        try {
            // unprotected, it would go into the tunnel and never reach the lender
            taken = protect(fd) && (network == null || tie(fd, network)) && executor.call { take(fd) }
        } finally {
            if (!taken) NativeBridge.closeFd(fd)
        }
    }

    /** False when the link has just gone. */
    private fun tie(fd: Int, network: Network): Boolean = try {
        // fromFd duplicates the descriptor; tying the duplicate ties the socket
        ParcelFileDescriptor.fromFd(fd).use { network.bindSocket(it.fileDescriptor) }
        true
    } catch (e: java.io.IOException) {
        Log.w(TAG, "borrowing: could not use $network", e)
        false
    }

    // ---- engine thread ----

    /** Looks after the lines there are; the ones to add now come back. */
    private fun tick(targets: Map<Network?, Map<String, LinkKind>>): List<Wanted> {
        val now = SystemClock.uptimeMillis()
        if (name != Borrowing.deviceName) {
            // sent with every question and hello, so a lender can say who borrows and leave one out
            name = Borrowing.deviceName
            NativeBridge.relaySetName(LinkPicks.wireName(Borrowing.deviceName).toByteArray())
        }
        if (picks != Borrowing.picks) {
            picks = Borrowing.picks
            for ((key, line) in lines.entries.toList()) {
                if (!picks.uses(line.device, line.kind)) drop(key, "its link was switched off")
            }
            policy.askAgain()
        }
        if (lines.isNotEmpty()) {
            val paths = tunnel.getPaths()
            for ((key, line) in lines.entries.toList()) {
                val st = tunnel.relayStatus(line.handle)
                if (st == null) {
                    drop(key, "the engine let it go")
                    policy.rest(key, now)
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
                val why = policy.check(key, now, health)
                if (why != null) {
                    drop(key, why)
                } else if (now - line.helloMs >= HELLO_MS) {
                    line.helloMs = now
                    tunnel.relayHello(line.handle)
                }
            }
        }
        // a line is only added to a tunnel that is up; one that is reconnecting is left alone
        if (tunnel.getState() != STATE_ESTABLISHED) {
            show(now)
            return emptyList()
        }
        if (policy.probeDue(now)) {
            for ((network, search) in searches) {
                val ask = targets[network].orEmpty()
                search.asked = ask
                for (ip in ask.keys) NativeBridge.relayProbe(search.fd, BorrowPolicy.bytes(ip) ?: continue, token)
            }
        }
        val wanted = mutableListOf<Wanted>()
        for ((network, search) in searches) {
            while (true) {
                val o = NativeBridge.relayReadOffer(search.fd) ?: break
                val address = (0..3).joinToString(".") { (o[it].toInt() and 255).toString() }
                val kind = search.asked[address] ?: continue
                val key = BorrowPolicy.key(address, network?.networkHandle ?: 0L.takeIf { kind.slow })
                val name = String(o, 5, o.size - 5, Charsets.UTF_8)
                val device = name.trim().ifEmpty { address }
                seen[key] = Seen(device, kind, o[4].toInt() and BorrowPolicy.CELLULAR != 0, o[4].toInt() and BorrowPolicy.NOT_YOU != 0, now)
                if (wanted.any { it.key == key } || !picks.uses(device, kind)) continue
                if (picks.role(LinkPicks.device(device)) == LineRole.OFF) continue
                policy.replaces(key, name, o[4].toInt(), now)?.let { drop(it, "its device is on a better link now") }
                val label = policy.offer(key, name, o[4].toInt(), now) ?: continue
                if (wanted.none { it.label == label }) wanted += Wanted(key, address, label, network, device, kind)
            }
        }
        show(now)
        return wanted
    }

    /** What the Links tab lists: a device's answer counts until it has missed three questions. */
    private fun show(now: Long) {
        seen.values.removeAll { now - it.atMs > SEEN_MS }
        Borrowing.foundState.value = seen.entries.groupBy { it.value.device to it.value.kind }.map { (at, all) ->
            FoundLink(at.first, at.second, shares = all.any { it.value.shares }, inUse = all.any { it.key in lines }, refusesUs = all.any { it.value.refusesUs })
        }
    }

    private fun closeSearches(which: (Network?) -> Boolean) {
        for (n in searches.keys.filter(which)) searches.remove(n)?.let { NativeBridge.closeFd(it.fd) }
    }

    private fun add(w: Wanted, fd: Int): Boolean {
        val now = SystemClock.uptimeMillis()
        val ip = BorrowPolicy.bytes(w.address) ?: return false
        // Bluetooth is too slow to bond like the rest: under wlb the flag makes it
        // an extra line for uploads (engine-patches.sh 15). Moved to Wi-Fi the line
        // is a new path, without the flag.
        val waits = when (picks.role(LinkPicks.device(w.device))) {
            LineRole.TOGETHER -> backup || w.kind == LinkKind.BLUETOOTH
            LineRole.MAIN -> false
            else -> true
        }
        val handle = tunnel.addRelayPath(fd, w.label, ip, token, waits)
        if (handle < 0) {
            policy.rest(w.key, now)
            log(2, "borrowing: ${w.label} at ${w.address} could not be added")
            return false
        }
        tunnel.setPathPriority(handle, picks.priorityOf(w.label))
        lines[w.key] = Line(handle, fd, w.label, w.device, w.kind)
        policy.added(w.key, w.label, now)
        log(1, "borrowing: added ${w.label} (${w.address}, over ${w.kind.shown})")
        return true
    }

    private fun drop(key: String, why: String) {
        val line = lines.remove(key) ?: return
        policy.removed(key)
        log(1, "borrowing: dropped ${line.label}: $why")
        // as PathManager drops one of the phone's own: remove, close, released
        tunnel.removePath(line.handle)
        NativeBridge.closeFd(line.fd)
        checkReleased(tunnel.pathReleased(line.handle), line.label)
    }

    /** Whether the device at the other end of [network] already lends a line that works. Engine thread. */
    fun covers(network: Network): Boolean {
        val answering = lines.values.filter { line ->
            tunnel.relayStatus(line.handle)?.let { it[0].toInt() == 1 && it[1] in 0..ANSWER_MS } == true
        }.map { it.label }.toSet()
        return BorrowPolicy.covers(network.networkHandle, seen.mapValues { it.value.device }, answering)
    }

    /** The reactor found this line's socket closed behind us (PathManager.handleBadFd). False: not a borrowed line. */
    fun handleBadFd(handle: Long): Boolean {
        val (key, line) = lines.entries.firstOrNull { it.value.handle == handle } ?: return false
        lines.remove(key)
        policy.removed(key)
        policy.rest(key, SystemClock.uptimeMillis())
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
        closeSearches { true }
        Borrowing.foundState.value = emptyList()
    }

    companion object {
        private const val TAG = "BorrowedLines"
        private const val HELLO_MS = 2000L
        /** A line that answered this recently works (the iPhone's LenderHotspot.answerMs). */
        private const val ANSWER_MS = 5000L
        private const val SEEN_MS = 32_000L
        /** MQVPN_STATE_ESTABLISHED */
        private const val STATE_ESTABLISHED = 4
        /** MQVPN_PATH_ACTIVE, MQVPN_PATH_DEGRADED */
        private val CARRYING = 1..2

        /** Local addresses of the devices that may lend, given by the app (Tunnel.kt). Called from an IO thread. */
        @Volatile var lenders: () -> List<String> = { emptyList() }

        /** The links Android doesn't route to by itself. Called from an IO thread. */
        @Volatile var links: () -> List<Link> = { emptyList() }

        /** Which kind of link each address is on. Called from an IO thread. */
        @Volatile var kinds: (Network?, List<String>) -> Map<String, LinkKind> =
            { _, addresses -> addresses.associateWith { LinkKind.WIFI } }

        /** This phone's own addresses: its own lender must never be borrowed from. */
        private fun ownAddresses(): Set<String> =
            NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
                .flatMap { it.inetAddresses.toList() }
                .mapNotNull { it.hostAddress }
                .toSet()
    }
}

/** Another device's internet over Bluetooth or a cable, and where on it a lender may be. */
class Link(val network: Network, val addresses: List<String>)

/** The app's side of [BorrowedLines]. */
object Borrowing {
    /** Where to look: the local addresses of your devices that share, asked for every second while borrowing. */
    fun lookAt(
        addresses: () -> List<String>,
        links: () -> List<Link>,
        kinds: (Network?, List<String>) -> Map<String, LinkKind>,
    ) {
        BorrowedLines.lenders = addresses
        BorrowedLines.links = links
        BorrowedLines.kinds = kinds
    }

    /** The links chosen by hand; a change applies within a second or two. */
    @Volatile var picks = LinkPicks()

    /** This phone's name, as the devices it borrows from show it. */
    @Volatile var deviceName = ""

    internal val foundState = MutableStateFlow<List<FoundLink>>(emptyList())

    /** The devices that answer now, on each link; empty while not borrowing. */
    val found: StateFlow<List<FoundLink>> = foundState.asStateFlow()
}
