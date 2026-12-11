// The super network (Ponte style): this phone and your other devices on your
// server, wherever each one is. While connected, the phone says hello to your
// server every 15 seconds (tools/bondtun-agent.py, through the tunnel, with
// the server key) and gets the whole list back: each device's name, its
// address in the tunnel (every other device reaches it there, on any
// network), its local networks and lines, and whether it shares them. A
// device borrowing lines finds this phone by those local addresses.
package com.faxe.bondtun

import android.content.Context
import com.faxe.bondtun.profile.ProfileValues
import com.mqvpn.sdk.core.model.MqvpnState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.UUID

@Serializable
data class NetLan(val ip: String, val prefix: Int, @SerialName("if") val iface: String = "")

@Serializable
data class NetDevice(
    val id: String,
    val name: String,
    val platform: String = "other",
    /** Its address in the tunnel: every other device reaches it there. */
    val ip: String = "",
    val online: Boolean = false,
    /** Seconds since its last hello. */
    val seen: Int = 0,
    val lan: List<NetLan> = emptyList(),
    val lines: List<String> = emptyList(),
    val sharing: Boolean = false,
)

@Serializable
data class NetHello(
    val id: String,
    val name: String,
    val platform: String,
    val lan: List<NetLan>,
    val lines: List<String>,
    val sharing: Boolean,
)

@Serializable
data class NetList(val devices: List<NetDevice> = emptyList(), val you: String? = null)

data class NetworkStatus(
    val devices: List<NetDevice> = emptyList(),
    /** This phone's id in the list. */
    val me: String = "",
    val error: String? = null,
)

object SuperNetwork {
    private const val AGENT_PORT = 8765

    private val status = MutableStateFlow(NetworkStatus())
    val state: StateFlow<NetworkStatus> = status.asStateFlow()

    private lateinit var app: Context
    private var job: Job? = null
    private var gateway: String? = null

    fun init(context: Context, scope: CoroutineScope) {
        app = context.applicationContext
        status.value = status.value.copy(me = deviceId())
        scope.launch {
            Tunnel.state.collect { s ->
                if (s is MqvpnState.Connected) start(scope, s.tunnelInfo.serverIp) else stop()
            }
        }
    }

    private fun start(scope: CoroutineScope, serverIp: String) {
        if (job?.isActive == true && gateway == serverIp) return
        job?.cancel()
        gateway = serverIp
        job = scope.launch {
            while (true) {
                val began = System.nanoTime()
                hello(serverIp)
                delay(helloWait((System.nanoTime() - began) / 1_000_000))
            }
        }
    }

    private fun stop() {
        job?.cancel()
        job = null
        gateway = null
    }

    /** A random id kept on this phone, so two devices with one name stay two. */
    private fun deviceId(): String {
        val prefs = app.getSharedPreferences("bondtun", Context.MODE_PRIVATE)
        prefs.getString("network.id", null)?.let { return it }
        val id = "android-" + UUID.randomUUID().toString()
        prefs.edit().putString("network.id", id).apply()
        return id
    }

    private suspend fun hello(serverIp: String) {
        val key = ConfigStore.config.value.currentExit?.key?.trim().orEmpty()
        if (key.isEmpty() || serverIp.isEmpty()) return
        val profile = ProfileStore.profile.value.values
        val body = ConfigStore.json.encodeToString(NetHello.serializer(), helloFor(profile))
        // a try that doesn't reach the agent is tried again (HelloRound.kt)
        val result = helloRound(pause = { delay(it) }) {
            withContext(Dispatchers.IO) { runCatching { post(serverIp, key, body) } }
        }
        result.fold(
            onSuccess = { (code, text) ->
                if (code == 200) {
                    val list = runCatching { ConfigStore.json.decodeFromString(NetList.serializer(), text) }.getOrNull()
                    status.value = if (list != null) {
                        status.value.copy(devices = list.devices, error = null)
                    } else {
                        status.value.copy(error = "The server's answer didn't make sense.")
                    }
                } else if (code == 404) {
                    status.value = status.value.copy(
                        error = "Your server doesn't have the super network yet: run tools/exit-server.sh on it.",
                    )
                } else {
                    status.value = status.value.copy(error = "The server said $code.")
                }
            },
            onFailure = {
                status.value = status.value.copy(
                    error = "Couldn't reach your server's agent in $HELLO_TRIES tries (run tools/exit-server.sh on it): ${it.message}",
                )
            },
        )
    }

    /**
     * Plain HTTP on a raw socket, inside the encrypted tunnel: Android's
     * cleartext rules are for its HTTP stack, and the agent only answers
     * through the tunnel anyway. Returns (status, body).
     */
    private fun post(host: String, key: String, json: String): Pair<Int, String> {
        val payload = json.toByteArray()
        Socket().use { s ->
            s.connect(InetSocketAddress(host, AGENT_PORT), HELLO_CONNECT_MS.toInt())
            s.soTimeout = HELLO_CONNECT_MS.toInt()
            val head = "POST /v1/network HTTP/1.1\r\n" +
                "Host: $host:$AGENT_PORT\r\n" +
                "Authorization: Bearer $key\r\n" +
                "Content-Type: application/json\r\n" +
                "Content-Length: ${payload.size}\r\n" +
                "Connection: close\r\n\r\n"
            s.getOutputStream().apply { write(head.toByteArray()); write(payload); flush() }
            val text = s.getInputStream().readBytes().toString(Charsets.UTF_8)
            val code = text.substringBefore("\r\n").split(" ").getOrNull(1)?.toIntOrNull()
                ?: throw IllegalStateException("no HTTP answer")
            return code to text.substringAfter("\r\n\r\n", "")
        }
    }

    private fun helloFor(profile: ProfileValues): NetHello = NetHello(
        id = deviceId(),
        name = profile.deviceName.take(40),
        platform = "android",
        lan = localNetworks(),
        lines = Tunnel.live.value.lanes.map { it.name }.distinct().take(8),
        sharing = ShareService.state.value.running,
    )

    /**
     * This phone's local networks: Wi-Fi, its hotspot, Ethernet, USB and
     * Bluetooth tethering. Not the cellular data interfaces (rmnet, ccmni) nor
     * the tunnel: those are no place another device can reach it.
     */
    private fun localNetworks(): List<NetLan> {
        val local = listOf("wlan", "swlan", "ap", "eth", "rndis", "usb", "bt-pan", "wigig", "nan", "aware")
        return runCatching {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback && local.any { p -> it.name.startsWith(p) } }
                .flatMap { nif ->
                    nif.interfaceAddresses.mapNotNull { a ->
                        val ip = a.address as? Inet4Address ?: return@mapNotNull null
                        if (!ip.isSiteLocalAddress && !ip.isLinkLocalAddress) return@mapNotNull null
                        NetLan(ip.hostAddress ?: return@mapNotNull null, a.networkPrefixLength.toInt(), nif.name)
                    }
                }
                .take(8)
        }.getOrDefault(emptyList())
    }
}
