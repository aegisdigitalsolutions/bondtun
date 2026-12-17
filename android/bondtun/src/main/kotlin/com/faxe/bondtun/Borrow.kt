// Borrowing: the S26 bonds the cellular lines your other devices lend (the
// iPhone, the AT&T phone), the way the iPhone already does
// (ios/Tunnel/RelayManager.swift). While the tunnel runs, this finds the
// lenders on the Wi-Fi (a probe to every address of the Wi-Fi's subnet and
// to the sharing devices the server lists, every 2 s for the first 20 s on a
// Wi-Fi, then every 10 s) and hands the engine one line per lender's
// cellular (the SDK keeps the paths: tools/android/BorrowedLines.kt).
//
// Cellular only: a lender's Wi-Fi line is this same Wi-Fi, which this phone
// either uses itself or, on the capped AT&T Wi-Fi, keeps as a lane.
package com.faxe.bondtun

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.SystemClock
import com.mqvpn.sdk.core.model.BorrowedLine
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.security.MessageDigest

/** The lender protocol's small messages (relay/bt_relay.h). Pure: tested on the JVM. */
object BorrowWire {
    const val PORT = 4600
    const val UPLINK_CELL = 0
    private const val VER: Byte = 1

    /** First 8 bytes of SHA-256("bondtun-relay|" + team key): only your devices lend to you. */
    fun token(team: String): ByteArray =
        MessageDigest.getInstance("SHA-256").digest("bondtun-relay|$team".toByteArray(Charsets.UTF_8)).copyOf(8)

    fun probe(token: ByteArray): ByteArray = byteArrayOf(0, 'P'.code.toByte(), VER) + token

    data class Offer(val mask: Int, val name: String)

    /** A lender's answer to a probe: which lines it lends and its name; null for anything else. */
    fun offer(buf: ByteArray, len: Int): Offer? {
        if (len < 5 || buf[0] != 0.toByte() || buf[1] != 'O'.code.toByte() || buf[2] != VER) return null
        val nl = minOf(buf[4].toInt() and 0xff, len - 5)
        return Offer(buf[3].toInt() and 0xff, String(buf, 5, nl, Charsets.UTF_8))
    }

    /** "Jeff's iPhone" -> "Jeff's iP cell": the engine keeps 15 bytes of a line's name. */
    fun label(name: String, uplink: Int): String {
        val suffix = if (uplink == UPLINK_CELL) " cell" else " wifi"
        var base = name.trim()
        while ((base + suffix).toByteArray(Charsets.UTF_8).size > 15 && base.isNotEmpty()) base = base.dropLast(1)
        return base + suffix
    }

    /** Every other address of a small subnet; on a big one, just the usual router address. */
    fun targets(ip: Int, prefix: Int): List<Int> {
        val hostBits = 32 - prefix
        val net = if (prefix <= 0) 0 else ip and (-1 shl hostBits)
        val all = if (hostBits in 2..10) (1 until (1 shl hostBits) - 1).map { net or it } else listOf(net or 1)
        return all.filter { it != ip }
    }

    fun ipString(a: Int): String = "${a ushr 24}.${(a ushr 16) and 255}.${(a ushr 8) and 255}.${a and 255}"

    fun parseIp(s: String): Int? {
        val p = s.trim().split('.')
        if (p.size != 4) return null
        var a = 0
        for (x in p) {
            val v = x.toIntOrNull() ?: return null
            if (v !in 0..255) return null
            a = (a shl 8) or v
        }
        return a
    }

    data class Seen(val addr: Int, val name: String, val mask: Int)

    /**
     * The lines to borrow: each lender's cellular, one per name (a lender
     * answering at two addresses is one line), never this phone's own.
     */
    fun cellLines(seen: List<Seen>, self: Int): List<Pair<String, String>> {
        val out = LinkedHashMap<String, String>()
        for (s in seen.sortedBy { it.addr.toUInt() }) {
            if (s.addr == self || s.mask and (1 shl UPLINK_CELL) == 0) continue
            val label = label(s.name.ifBlank { ipString(s.addr) }, UPLINK_CELL)
            if (label !in out) out[label] = ipString(s.addr)
        }
        return out.map { (label, ip) -> label to ip }
    }
}

/** Finds the lenders on the Wi-Fi while the tunnel runs; [apply] gets the lines to bond. */
class Borrower(
    private val context: Context,
    private val scope: CoroutineScope,
    private val apply: (List<BorrowedLine>) -> Unit,
) {
    private class Lender(val name: String, val mask: Int, val lastSeen: Long)

    @Volatile private var wifi: Network? = null
    @Volatile private var lan: Pair<Int, Int>? = null // this phone's address, prefix
    private val lenders = java.util.concurrent.ConcurrentHashMap<Int, Lender>()
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var job: Job? = null
    private var applied: List<String>? = null

    fun start() {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) {
                val a = lp.linkAddresses.firstOrNull { it.address is Inet4Address } ?: return
                val ip = int4(a.address.address)
                val now = ip to a.prefixLength
                if (wifi != network || lan != now) {
                    wifi = network
                    lan = now
                    lenders.clear()
                    EventLog.add("Borrowing: on Wi-Fi ${BorrowWire.ipString(ip)}/${a.prefixLength}, looking for your devices that share")
                }
            }

            override fun onLost(network: Network) {
                if (network == wifi) {
                    wifi = null
                    lan = null
                    lenders.clear()
                }
            }
        }
        runCatching {
            cm.registerNetworkCallback(
                NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), cb,
            )
            callback = cb
        }.onFailure { EventLog.add("Borrowing: Android refused to watch the Wi-Fi: ${it.message}") }
        job = scope.launch(Dispatchers.IO) { loop() }
    }

    fun stop() {
        job?.cancel()
        job = null
        val cm = context.getSystemService(ConnectivityManager::class.java)
        callback?.let { cb -> runCatching { cm?.unregisterNetworkCallback(cb) } }
        callback = null
        push(emptyList())
    }

    private suspend fun loop() {
        var sock: DatagramSocket? = null
        var sockNet: Network? = null
        var joined = 0L
        var lastProbe = 0L
        try {
            while (currentCoroutineContext().isActive) {
                val profile = ProfileStore.values
                val team = profile.teamKey.trim()
                val on = team.isNotEmpty() && profile.string("lines.borrow").lowercase() != "false"
                val n = wifi
                val l = lan
                if (!on || n == null || l == null) {
                    sock?.close()
                    sock = null
                    sockNet = null
                    lenders.clear()
                    push(emptyList())
                    delay(2000)
                    continue
                }
                if (sock == null || sockNet != n) {
                    sock?.close()
                    sock = runCatching { open(n) }.getOrNull()
                    sockNet = n
                    joined = SystemClock.elapsedRealtime()
                    lastProbe = 0
                    if (sock == null) {
                        EventLog.add("Borrowing: no socket on the Wi-Fi; trying again shortly")
                        delay(5000)
                        continue
                    }
                }
                val s = sock
                val token = BorrowWire.token(team)
                val now = SystemClock.elapsedRealtime()
                val every = if (now - joined < 20_000) 2_000L else 10_000L
                if (now - lastProbe >= every) {
                    lastProbe = now
                    probe(s, token, l)
                }
                readOffers(s, l.first, until = now + 1000)
                val t = SystemClock.elapsedRealtime()
                lenders.entries.removeIf { t - it.value.lastSeen > 35_000 }
                val seen = lenders.map { (addr, v) -> BorrowWire.Seen(addr, v.name, v.mask) }
                val backup = profile.string("lines.borrowed-lines").lowercase() == "backup"
                push(BorrowWire.cellLines(seen, l.first).map { (label, ip) ->
                    BorrowedLine(label, ip, BorrowWire.UPLINK_CELL, n, token, backup)
                })
            }
        } finally {
            sock?.close()
        }
    }

    private fun open(n: Network): DatagramSocket {
        val s = DatagramSocket(null as SocketAddress?)
        try {
            n.bindSocket(s)
            s.bind(InetSocketAddress(0))
            s.soTimeout = 200
            return s
        } catch (e: Exception) {
            s.close()
            throw e
        }
    }

    private fun probe(s: DatagramSocket, token: ByteArray, l: Pair<Int, Int>) {
        val msg = BorrowWire.probe(token)
        val net = SuperNetwork.state.value
        val listed = net.devices.filter { it.id != net.me && it.sharing && it.online }
            .flatMap { d -> d.lan.mapNotNull { BorrowWire.parseIp(it.ip) } }
        for (t in (BorrowWire.targets(l.first, l.second) + listed).distinct()) {
            if (t == l.first) continue
            runCatching {
                s.send(DatagramPacket(msg, msg.size, InetAddress.getByAddress(bytes4(t)), BorrowWire.PORT))
            }
        }
    }

    private fun readOffers(s: DatagramSocket, self: Int, until: Long) {
        val buf = ByteArray(256)
        while (SystemClock.elapsedRealtime() < until) {
            val p = DatagramPacket(buf, buf.size)
            try {
                s.receive(p)
            } catch (e: SocketTimeoutException) {
                continue
            } catch (e: Exception) {
                return
            }
            val from = (p.address as? Inet4Address)?.let { int4(it.address) } ?: continue
            if (from == self) continue
            val o = BorrowWire.offer(p.data, p.length) ?: continue
            val known = lenders[from]
            if (known == null) EventLog.add("Borrowing: found ${o.name.ifBlank { BorrowWire.ipString(from) }} sharing at ${BorrowWire.ipString(from)}")
            lenders[from] = Lender(o.name, o.mask, SystemClock.elapsedRealtime())
        }
    }

    /** Hands the engine the lines when they changed. */
    private fun push(lines: List<BorrowedLine>) {
        val keys = lines.map { "${it.label}@${it.lender}" }
        if (keys == applied) return
        applied = keys
        EventLog.add(if (lines.isEmpty()) "Borrowing: no lines to borrow" else "Borrowing: ${lines.joinToString { it.toString() }}")
        apply(lines)
    }

    private companion object {
        fun int4(b: ByteArray): Int =
            ((b[0].toInt() and 255) shl 24) or ((b[1].toInt() and 255) shl 16) or ((b[2].toInt() and 255) shl 8) or (b[3].toInt() and 255)

        fun bytes4(a: Int): ByteArray =
            byteArrayOf((a ushr 24).toByte(), (a ushr 16).toByte(), (a ushr 8).toByte(), a.toByte())
    }
}
