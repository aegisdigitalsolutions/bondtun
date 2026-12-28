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
import java.net.Inet4Address
import java.util.concurrent.ConcurrentHashMap

object LocalLinks {
    private val links = ConcurrentHashMap<Network, LinkProperties>()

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
