// Turns Bondtun's settings into the mqvpn engine's configuration.
package com.faxe.bondtun

import android.net.InetAddresses
import com.mqvpn.sdk.core.model.MqvpnConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Inet6Address
import java.net.InetAddress
import java.util.concurrent.ConcurrentLinkedQueue

object Cidr {
    /** "1.2.3.4" -> "1.2.3.4/32"; null when it is not an address or a range. */
    fun normalize(s: String): String? {
        val parts = s.trim().split("/", limit = 2)
        val host = parts[0]
        if (host.isEmpty() || !InetAddresses.isNumericAddress(host)) return null
        val max = if (host.contains(':')) 128 else 32
        val prefix = if (parts.size == 2) (parts[1].trim().toIntOrNull() ?: return null) else max
        if (prefix !in 0..max) return null
        return "$host/$prefix"
    }

    fun parse(s: String): Pair<InetAddress, Int>? {
        val n = normalize(s) ?: return null
        val host = n.substringBefore('/')
        val prefix = n.substringAfter('/').toInt()
        return InetAddresses.parseNumericAddress(host) to prefix
    }
}

/** Private and link-local ranges: printers, casting, this phone's hotspot. */
val LOCAL_RANGES = listOf(
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10",
)

/**
 * Looks up the Go direct websites so their addresses can skip the tunnel.
 * Whatever has not answered within the budget is left out.
 */
suspend fun resolveDirect(targets: List<Pair<String, Boolean>>, budgetMs: Long = 4000): List<String> {
    val names = targets.flatMap { (name, www) ->
        if (www && !name.startsWith("www.")) listOf(name, "www.$name") else listOf(name)
    }.filter { it.isNotEmpty() }.distinct()
    if (names.isEmpty()) return emptyList()
    val found = ConcurrentLinkedQueue<String>()
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val jobs = names.map { name ->
        scope.launch {
            val addrs = runCatching { InetAddress.getAllByName(name) }.getOrNull() ?: return@launch
            for (a in addrs) {
                val host = a.hostAddress?.substringBefore('%') ?: continue
                found.add(if (a is Inet6Address) "$host/128" else "$host/32")
            }
        }
    }
    withTimeoutOrNull(budgetMs) { jobs.joinAll() }
    scope.cancel()
    return found.toList().distinct()
}

fun AppConfig.dnsServers(): List<String> = engine.dns
    .map { it.trim() }
    .filter { it.isNotEmpty() && InetAddresses.isNumericAddress(it) }
    .distinct()
    .take(8)
    .ifEmpty { listOf("1.1.1.1", "1.0.0.1") }

/** The engine's configuration for the current mode, location, lines and rules. */
fun AppConfig.engineConfig(exit: Exit): MqvpnConfig {
    val ports = callPorts()
    // Copied onto every line: call ports, plus DNS (port 53) with DNS boost on.
    val copied = ports.toMutableList()
    if (engine.dnsBoost && 53 !in copied) copied += 53

    var redundant = copied.isNotEmpty()
    var redundantPorts: List<Int> = copied
    val scheduler = when (mode) {
        Mode.SPEED, Mode.SECURITY -> MqvpnConfig.Scheduler.WLB
        Mode.CALLS -> {
            // Every outgoing UDP packet is copied onto every line (an empty
            // list means all UDP). Call audio rides on ports nobody can list
            // ahead of time (SIP's RTP, WhatsApp, Teams), so copy them all.
            redundant = true
            redundantPorts = emptyList()
            MqvpnConfig.Scheduler.MIN_RTT
        }
        Mode.MONEY -> MqvpnConfig.Scheduler.FAILOVER
    }

    return MqvpnConfig(
        serverAddress = exit.host.trim(),
        serverPort = exit.port,
        authKey = exit.key,
        serverPin = exit.pin.trim().ifEmpty { null },
        multipathEnabled = true,
        scheduler = scheduler,
        // the exit server allows it (AllowClientScheduler), so downloads follow the same plan
        requestServerScheduler = true,
        reconnect = true,
        reconnectIntervalSec = 3,
        killSwitch = mode == Mode.SECURITY,
        dnsServers = dnsServers(),
        reorderEnabled = engine.reorder && mode != Mode.CALLS,
        reorderProfile = MqvpnConfig.ReorderProfile.CELLULAR_BOND,
        reorderPorts = listOf(443),
        redundantEnabled = redundant,
        redundantPorts = redundantPorts,
        hybridEnabled = engine.hybridTcp,
        hybridTcpMode = MqvpnConfig.HybridTcpMode.AUTO,
        pathMtu = engine.packetSize.mtu,
        wifiPathEnabled = lines.wifi,
        cellularPathEnabled = lines.cellular,
        ethernetPathEnabled = true,
        // Both lines carry traffic from the first packet. Only Money keeps
        // cellular waiting as the backup of Wi-Fi.
        wifiPathBackup = false,
        cellularPathBackup = mode == Mode.MONEY,
        ethernetPathBackup = false,
        bluetoothPathBackup = false,
    )
}
