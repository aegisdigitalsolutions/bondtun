// Bondtun (tools/android-patches.sh 7): a line another device lends, as the app
// asks the SDK for it. Copied into the SDK's sdk-core module by the patch.
package com.mqvpn.sdk.core.model

import android.net.Network

/**
 * One borrowed line: the [uplink] (0 cellular, 1 Wi-Fi) of the device at
 * [lender] (its address on the local network), reached over [network]. The
 * path's datagrams go to the lender (relay/bt_relay.h, UDP 4600), which
 * forwards them to the exit server out of that line. [token] is the team's
 * 8-byte relay token; [label] is the name the path shows (at most 15 bytes).
 */
class BorrowedLine(
    val label: String,
    val lender: String,
    val uplink: Int,
    val network: Network,
    val token: ByteArray,
    val backup: Boolean = false,
) {
    /** One path per line: the same lender line over the same network is the same line. */
    val key: String get() = "$lender/$uplink/$network"

    override fun toString(): String = "$label ($lender)"
}
