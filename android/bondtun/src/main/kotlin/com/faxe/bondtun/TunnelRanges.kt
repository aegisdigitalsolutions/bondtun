package com.faxe.bondtun

// The tunnel's own addresses. On Android 13+ the tunnel sends the private
// ranges (LOCAL_RANGES, 10.0.0.0/8 among them) to the local network, and the
// tunnel itself lives in 10/8, so these go back in on top: Android picks the
// longest match, so they win over the excluded /8.
//
// The server hands each device a /32 (mqvpn's ADDRESS_ASSIGN), so the
// device's prefix says nothing about the subnet. Bondtun's subnets are /24s
// with the server on .1 (the engine's own gateway, and iOS's ServerAgent):
//   - this device's own /24, whatever subnet its server uses: the agent and
//     the devices next to it
//   - 10.8.0.0/24, the main subnet tools/exit-server.sh sets up
//   - 10.9.0.0/16, the country locations (tools/exit-locations.sh: 10.9.i.0/24)
// so devices on the main link and on any location reach each other.

/** Bondtun's tunnel subnets, the same on every Bondtun server. */
val BONDTUN_TUNNEL_RANGES = listOf("10.8.0.0/24", "10.9.0.0/16")

/** What stays inside the tunnel for a device with this tunnel address. */
fun tunnelRanges(assignedIp: String): List<String> {
    val parts = assignedIp.trim().split('.')
    val ownSubnet = if (parts.size == 4 && parts.all { it.toIntOrNull() in 0..255 }) {
        "${parts[0].toInt()}.${parts[1].toInt()}.${parts[2].toInt()}.0/24"
    } else {
        null
    }
    return (listOfNotNull(ownSubnet) + BONDTUN_TUNNEL_RANGES).distinct()
}
