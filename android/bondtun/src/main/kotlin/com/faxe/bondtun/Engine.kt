// The one engine configuration the S26 runs, and the server links it reads.
package com.faxe.bondtun

import android.net.InetAddresses
import android.net.Uri
import com.mqvpn.sdk.core.model.MqvpnConfig
import java.net.InetAddress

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

/** DNS through the tunnel: Cloudflare and Google, two of each. */
val DNS_SERVERS = listOf("1.1.1.1", "8.8.8.8", "1.0.0.1", "8.8.4.4")

object ServerLink {
    /** Links copied out of a terminal arrive with quotes, spaces and line breaks. */
    private fun squash(raw: String): String =
        raw.filterNot { it.isWhitespace() || it == '"' || it == '\'' || it == '`' || it == '<' || it == '>' }

    /**
     * One mqvpn://host:port?key=…&pin=… link. Bondtun's server also adds
     * name=, flag= and relay=1 (a country it reaches through another VPN).
     */
    fun parse(raw: String): Exit? {
        val s = squash(raw)
        val at = s.indexOf("mqvpn://")
        if (at < 0) return null
        val uri = runCatching { Uri.parse(s.substring(at).trimEnd(',', ';')) }.getOrNull() ?: return null
        val host = uri.host?.takeIf { it.isNotEmpty() } ?: return null
        // Decode once and keep '+' as '+', like the engine's own parser
        // (getQueryParameter would turn a '+' in a key into a space).
        val query = (uri.encodedQuery ?: "").split('&').mapNotNull { part ->
            val eq = part.indexOf('=')
            if (eq <= 0) null else part.substring(0, eq) to Uri.decode(part.substring(eq + 1))
        }.toMap()
        fun value(name: String): String? = query[name]?.takeIf { it.isNotBlank() }
        val key = value("key") ?: return null
        val port = if (uri.port in 1..65535) uri.port else 443
        return Exit(
            name = value("name") ?: host,
            flag = value("flag") ?: "🌐",
            host = host,
            port = port,
            key = key,
            pin = value("pin").orEmpty(),
            relayed = value("relay") == "1",
        )
    }

    /** Every link in a pasted block (the server prints one per location). */
    fun parseAll(raw: String): List<Exit> =
        squash(raw).split("mqvpn://").drop(1).filter { it.isNotEmpty() }.mapNotNull { parse("mqvpn://$it") }
}

/**
 * The S26's one configuration. Both lines carry traffic from the first packet;
 * each connection and each call stays on one line (no spraying a call across
 * lines with different delays); DNS lookups go out on every line at once; no
 * TCP lane, so uploads never queue up on the phone.
 */
fun AppConfig.engineConfig(exit: Exit): MqvpnConfig = MqvpnConfig(
    serverAddress = exit.host.trim(),
    serverPort = exit.port,
    authKey = exit.key,
    serverPin = exit.pin.trim().ifEmpty { null },
    multipathEnabled = true,
    scheduler = MqvpnConfig.Scheduler.WLB_UDP_PIN,
    // the exit server allows it (AllowClientScheduler), so downloads follow the same plan
    requestServerScheduler = true,
    reconnect = true,
    reconnectIntervalSec = 3,
    killSwitch = false,
    dnsServers = DNS_SERVERS,
    reorderEnabled = true,
    reorderProfile = MqvpnConfig.ReorderProfile.CELLULAR_BOND,
    reorderPorts = listOf(443),
    redundantEnabled = true,
    redundantPorts = listOf(53),
    hybridEnabled = false,
    pathMtu = 0,
    wifiPathEnabled = lines.wifi,
    cellularPathEnabled = lines.cellular,
    ethernetPathEnabled = true,
    wifiPathBackup = false,
    cellularPathBackup = false,
    ethernetPathBackup = false,
    bluetoothPathBackup = false,
)
