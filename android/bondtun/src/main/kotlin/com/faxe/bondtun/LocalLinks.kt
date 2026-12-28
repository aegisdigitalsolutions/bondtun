// Links to other devices that Android doesn't route to by itself: their
// internet over Bluetooth or a cable. This phone's Wi-Fi and its own hotspot
// (with everything that joined it) need nothing: Android finds those. Used to
// borrow lines there too (tools/android/BorrowedLines.kt).
package com.faxe.bondtun

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import com.mqvpn.sdk.core.borrow.Link
import com.mqvpn.sdk.core.borrow.LinkKind
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.ConcurrentHashMap

object LocalLinks {
    private val links = ConcurrentHashMap<Network, LinkProperties>()
    /** The interfaces that joined a Wi-Fi network; any other Wi-Fi one is this phone's hotspot. */
    private val wifi = ConcurrentHashMap<Network, String>()

    fun init(context: Context) {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return
        for (transport in listOf(NetworkCapabilities.TRANSPORT_BLUETOOTH, NetworkCapabilities.TRANSPORT_ETHERNET)) {
            // registered, not requested: it uses a link that is there and never asks for one
            cm.registerNetworkCallback(
                NetworkRequest.Builder().addTransportType(transport).build(),
                object : ConnectivityManager.NetworkCallback() {
                    override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                        if (links.put(network, properties) == null) {
                            EventLog.add("Link to another device: ${properties.interfaceName}")
                        }
                    }

                    override fun onLost(network: Network) {
                        links.remove(network)
                    }
                },
            )
        }
        cm.registerNetworkCallback(
            NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(),
            object : ConnectivityManager.NetworkCallback() {
                override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                    properties.interfaceName?.let { wifi[network] = it }
                }

                override fun onLost(network: Network) {
                    wifi.remove(network)
                }
            },
        )
    }

    /** Which kind of link each of [addresses] is on: that of [network], or of this phone's interface in the same subnet. */
    fun kinds(network: Network?, addresses: List<String>): Map<String, LinkKind> {
        val joined = wifi.values.toSet()
        if (network != null) {
            val kind = LinkKind.of(links[network]?.interfaceName.orEmpty(), joined)
            // tied links are Bluetooth or cables, whatever their interface is called
            return addresses.associateWith { if (kind.slow) kind else LinkKind.CABLE }
        }
        val nets = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().flatMap { i ->
            i.interfaceAddresses.filter { it.address is Inet4Address }
                .map { Triple(i.name, it.address.hostAddress.orEmpty(), it.networkPrefixLength.toInt()) }
        }
        return addresses.associateWith { a ->
            // on none of them: behind the router of the Wi-Fi it joined
            nets.firstOrNull { (_, ip, prefix) -> sameNet(a, ip, prefix) }?.let { LinkKind.of(it.first, joined) } ?: LinkKind.WIFI
        }
    }

    /** Per link, who to ask for lines: its router (the device sharing it) and those of [known] that are on it. */
    fun lenders(known: List<String>): List<Link> = links.map { (network, p) ->
        val routers = p.routes.filter { it.isDefaultRoute }.mapNotNull { (it.gateway as? Inet4Address)?.hostAddress }
        val nets = p.linkAddresses.filter { it.address is Inet4Address }
            .mapNotNull { a -> a.address.hostAddress?.let { it to a.prefixLength } }
        Link(network, (routers + known.filter { k -> nets.any { (ip, prefix) -> sameNet(k, ip, prefix) } }).distinct())
    }

    internal fun sameNet(a: String, b: String, prefix: Int): Boolean {
        val x = ipv4(a) ?: return false
        val y = ipv4(b) ?: return false
        return prefix in 1..32 && (x xor y) ushr (32 - prefix) == 0
    }

    private fun ipv4(s: String): Int? {
        val parts = s.split('.').map { it.toIntOrNull()?.takeIf { n -> n in 0..255 } ?: return null }
        if (parts.size != 4) return null
        return parts.fold(0) { acc, n -> (acc shl 8) or n }
    }
}
