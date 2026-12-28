// Wi-Fi Aware test (More → Switches → Wi-Fi Aware test): can this phone link straight to
// an iPhone, with no hotspot? Off unless started by hand. It carries no tunnel
// traffic and changes no line.
//
// First what the phone says it can do; iPhones only link to devices with Wi-Fi
// Aware 4.0 pairing. Then, if it can: find the iPhone's test
// (ios/Shared/AwareLinkTest.swift, same service name and same JSON), pair with
// the code the iPhone shows, ask for the link and count answers.
package com.faxe.bondtun

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.aware.AttachCallback
import android.net.wifi.aware.AwarePairingConfig
import android.net.wifi.aware.Characteristics
import android.net.wifi.aware.DiscoverySessionCallback
import android.net.wifi.aware.PeerHandle
import android.net.wifi.aware.ServiceDiscoveryInfo
import android.net.wifi.aware.SubscribeConfig
import android.net.wifi.aware.SubscribeDiscoverySession
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.aware.WifiAwareNetworkInfo
import android.net.wifi.aware.WifiAwareNetworkSpecifier
import android.net.wifi.aware.WifiAwareSession
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import androidx.annotation.RequiresApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.concurrent.thread

/** One datagram of the test: AwarePing in ios/Shared/AwareReport.swift. */
@Serializable
data class AwarePing(val n: Int, val reply: Boolean) {
    fun encode(): ByteArray = Json.encodeToString(serializer(), this).toByteArray()

    companion object {
        fun decode(bytes: ByteArray, length: Int): AwarePing? =
            runCatching { Json.decodeFromString(serializer(), String(bytes, 0, length)) }.getOrNull()
    }
}

/** What the phone says about Wi-Fi Aware. */
data class AwareAbility(
    val hardware: Boolean,
    val availableNow: Boolean,
    val pairing: Boolean,
    val links: Int?,
) {
    val verdict: String
        get() = when {
            !hardware -> "This phone has no Wi-Fi Aware: it can't link to iPhones directly."
            !pairing -> "This phone has Wi-Fi Aware but not the pairing iPhones require: it can't link to them directly."
            !availableNow -> "Able to pair, but Wi-Fi Aware is off right now. Turn on Wi-Fi and Location. " +
                "If it's only off while the hotspot is on, this phone can't do both at once."
            else -> "Able to pair. Worth trying the link below."
        }

    val lines: List<String>
        get() = listOf(
            "Wi-Fi Aware hardware: ${yes(hardware)}",
            "Usable right now: ${yes(availableNow)}",
            "Pairing iPhones require: ${yes(pairing)}",
            "Links at once: ${links ?: "not reported"}",
        )

    private fun yes(b: Boolean) = if (b) "yes" else "NO"
}

object AwareTest {
    /** Same as AwareLinkTest.serviceName on the iPhone. */
    const val SERVICE = "_bondtun-aware._udp"
    const val PERMISSION = Manifest.permission.NEARBY_WIFI_DEVICES
    private const val MAX_MS = 30 * 60_000L
    private const val MAX_LINES = 80

    data class State(
        val running: Boolean = false,
        /** The iPhone is showing a code: the screen asks for it. */
        val wantsCode: Boolean = false,
        val link: String? = null,
        val log: List<String> = emptyList(),
    )

    val state = MutableStateFlow(State())

    private var run: Any? = null   // the Run now going (API 34+)

    fun ability(ctx: Context): AwareAbility {
        val m = ctx.getSystemService(WifiAwareManager::class.java)
        val c = runCatching { m?.characteristics }.getOrNull()
        return AwareAbility(
            hardware = m != null && ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE),
            availableNow = runCatching { m?.isAvailable }.getOrNull() == true,
            pairing = Build.VERSION.SDK_INT >= 34 && c?.isAwarePairingSupported == true,
            links = if (Build.VERSION.SDK_INT >= 33) c?.numberOfSupportedDataPaths else null,
        )
    }

    @Synchronized
    fun start(ctx: Context) {
        if (Build.VERSION.SDK_INT < 34 || run != null) return
        state.value = State(running = true)
        run = Run(ctx.applicationContext).also { it.start() }
    }

    @Synchronized
    fun stop() {
        if (Build.VERSION.SDK_INT >= 34) (run as? Run)?.close()
        run = null
        state.value = state.value.copy(running = false, wantsCode = false)
    }

    fun code(text: String) {
        state.value = state.value.copy(wantsCode = false)
        if (Build.VERSION.SDK_INT >= 34) (run as? Run)?.pair(text.trim())
    }

    @Synchronized
    private fun note(text: String) {
        val time = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        state.value = state.value.let { it.copy(log = (it.log + "$time $text").takeLast(MAX_LINES)) }
    }

    /** One try, from Start to Stop. Callbacks all run on its own thread. */
    @RequiresApi(34)
    @SuppressLint("MissingPermission")   // the screen asks for it before Start
    private class Run(private val ctx: Context) {
        private val worker = HandlerThread("aware-test").apply { start() }
        private val handler = Handler(worker.looper)
        private val connectivity = ctx.getSystemService(ConnectivityManager::class.java)
        private var session: WifiAwareSession? = null
        private var discovery: SubscribeDiscoverySession? = null
        private var peer: PeerHandle? = null
        private var network: ConnectivityManager.NetworkCallback? = null
        private var socket: DatagramSocket? = null
        @Volatile private var closed = false

        fun start() {
            val m = ctx.getSystemService(WifiAwareManager::class.java)
            if (m == null) {
                note("No Wi-Fi Aware on this phone")
                return
            }
            handler.postDelayed({ note("Stopped after 30 minutes"); AwareTest.stop() }, MAX_MS)
            step("Turning on Wi-Fi Aware") {
                m.attach(object : AttachCallback() {
                    override fun onAttached(s: WifiAwareSession) {
                        if (closed) return s.close()
                        session = s
                        note("Wi-Fi Aware is on")
                        find(s)
                    }

                    override fun onAttachFailed() = note("Wi-Fi Aware would not turn on")
                }, handler)
            }
        }

        private fun find(s: WifiAwareSession) {
            val pairing = AwarePairingConfig.Builder()
                .setPairingSetupEnabled(true)
                .setPairingCacheEnabled(true)
                .setPairingVerificationEnabled(true)
                .setBootstrappingMethods(AwarePairingConfig.PAIRING_BOOTSTRAPPING_PIN_CODE_DISPLAY)
                .build()
            val config = SubscribeConfig.Builder().setServiceName(SERVICE).setPairingConfig(pairing).build()
            step("Looking for the iPhone") {
                s.subscribe(config, object : DiscoverySessionCallback() {
                    override fun onSubscribeStarted(d: SubscribeDiscoverySession) {
                        if (closed) return d.close()
                        discovery = d
                    }

                    override fun onSessionConfigFailed() = note("The phone refused the search")

                    override fun onServiceDiscovered(info: ServiceDiscoveryInfo) {
                        if (peer != null) return
                        peer = info.peerHandle
                        note("Found it (paired before: ${info.pairedAlias ?: "no"})")
                        if (info.pairedAlias != null) return link()
                        step("Asking the iPhone to show a code") {
                            discovery?.initiateBootstrappingRequest(
                                info.peerHandle, AwarePairingConfig.PAIRING_BOOTSTRAPPING_PIN_CODE_DISPLAY)
                        }
                    }

                    override fun onServiceLost(p: PeerHandle, reason: Int) {
                        note("Lost sight of it")
                        peer = null
                    }

                    override fun onBootstrappingSucceeded(p: PeerHandle, method: Int) {
                        note("The iPhone should be showing a code")
                        peer = p
                        state.value = state.value.copy(wantsCode = true)
                    }

                    override fun onBootstrappingFailed(p: PeerHandle) {
                        note("The iPhone did not show a code")
                        peer = null
                    }

                    override fun onPairingSetupSucceeded(p: PeerHandle, alias: String) {
                        note("Paired")
                        peer = p
                        link()
                    }

                    override fun onPairingSetupFailed(p: PeerHandle) {
                        note("Pairing failed")
                        peer = null
                    }

                    override fun onPairingVerificationSucceed(p: PeerHandle, alias: String) = note("Pairing checked")
                    override fun onPairingVerificationFailed(p: PeerHandle) = note("Pairing check failed")
                    override fun onSessionTerminated() = note("The search ended")
                }, handler)
            }
        }

        fun pair(code: String) {
            handler.post {
                val p = peer ?: return@post note("The iPhone is gone: stop and start again")
                step("Pairing") {
                    discovery?.initiatePairingRequest(
                        p, "bondtun-iphone", Characteristics.WIFI_AWARE_CIPHER_SUITE_NCS_PK_PASN_128, code)
                }
            }
        }

        private fun link() {
            val d = discovery ?: return
            val p = peer ?: return
            if (network != null) return
            val cb = object : ConnectivityManager.NetworkCallback() {
                private var started = false

                override fun onCapabilitiesChanged(n: Network, caps: NetworkCapabilities) {
                    val info = caps.transportInfo as? WifiAwareNetworkInfo ?: return
                    val address = info.peerIpv6Addr ?: return
                    if (started) return
                    started = true
                    note("LINKED, port ${info.port}")
                    thread(name = "aware-ping") { ping(n, InetSocketAddress(address, info.port)) }
                }

                override fun onLost(n: Network) = note("The link dropped")
                override fun onUnavailable() = note("The iPhone did not accept the link")
            }
            network = cb
            step("Asking for the link") {
                val request = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
                    .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                    .setNetworkSpecifier(WifiAwareNetworkSpecifier.Builder(d, p).build())
                    .build()
                connectivity.requestNetwork(request, cb, handler, 30_000)
            }
        }

        /** A numbered datagram a second; counts what comes back. */
        private fun ping(n: Network, to: InetSocketAddress) {
            try {
                val s = DatagramSocket()
                socket = s
                n.bindSocket(s)
                val sentAt = HashMap<Int, Long>()
                val buf = ByteArray(2048)
                var sent = 0
                var answered = 0
                var last = "none yet"
                while (!closed) {
                    sent++
                    sentAt[sent] = SystemClock.elapsedRealtime()
                    sentAt.remove(sent - 30)
                    val out = AwarePing(sent, reply = false).encode()
                    s.send(DatagramPacket(out, out.size, to))
                    val until = SystemClock.elapsedRealtime() + 1000
                    while (true) {
                        val left = until - SystemClock.elapsedRealtime()
                        if (left <= 0) break
                        s.soTimeout = left.toInt()
                        val got = DatagramPacket(buf, buf.size)
                        try {
                            s.receive(got)
                        } catch (_: SocketTimeoutException) {
                            break
                        }
                        val ping = AwarePing.decode(got.data, got.length) ?: continue
                        val at = sentAt.remove(ping.n)
                        if (ping.reply && at != null) {
                            answered++
                            last = "${SystemClock.elapsedRealtime() - at} ms"
                        }
                    }
                    state.value = state.value.copy(link = "$answered of $sent answered, last $last")
                }
            } catch (e: Exception) {
                if (!closed) note("Sending stopped: ${e.message}")
            }
        }

        private fun step(what: String, block: () -> Unit) {
            note(what)
            try {
                block()
            } catch (e: Exception) {
                note("$what failed: ${e.javaClass.simpleName} ${e.message}")
            }
        }

        fun close() {
            closed = true
            handler.removeCallbacksAndMessages(null)
            socket?.close()
            network?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
            runCatching { discovery?.close() }
            runCatching { session?.close() }
            worker.quitSafely()
        }
    }
}
