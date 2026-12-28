// Bondtun (tools/android-patches.sh 9, copied into the engine's SDK).
package com.mqvpn.sdk.core.borrow

/** How this phone reaches another device. */
enum class LinkKind(val shown: String) {
    WIFI("Wi-Fi"),
    HOTSPOT("this phone's hotspot"),
    BLUETOOTH("Bluetooth"),
    CABLE("a cable"),
    ;

    /** Used only while the device doesn't also answer on Wi-Fi or a hotspot. */
    val slow: Boolean get() = this == BLUETOOTH || this == CABLE

    companion object {
        /** The kind of an interface by its name; [wifi]: those that joined a Wi-Fi network. */
        fun of(iface: String, wifi: Set<String>): LinkKind = when {
            iface.startsWith("bt") -> BLUETOOTH
            listOf("rndis", "usb", "ncm", "eth").any { iface.startsWith(it) } -> CABLE
            iface in wifi -> WIFI
            else -> HOTSPOT // swlan0, ap0, wlan1: its name differs by phone
        }
    }
}

/** Another device found on a link, and whether its line is in use there. */
data class FoundLink(
    val device: String,
    val kind: LinkKind,
    /** It has cellular to share right now. */
    val shares: Boolean,
    val inUse: Boolean,
)

/**
 * Which links to other devices this phone uses, chosen by hand in the Links
 * tab. The same rules as the iPhone's LinkPicks.swift.
 */
data class LinkPicks(
    /** New links are used by themselves; off: only those switched on by hand. */
    val auto: Boolean = true,
    /** Links switched on or off by hand, by [key]. */
    val choices: Map<String, Boolean> = emptyMap(),
) {
    /**
     * Bluetooth is never used by itself: a line that slow, bonded like any
     * other, held downloads on the fast lines back in simulation.
     */
    fun uses(device: String, kind: LinkKind): Boolean =
        choices[key(device, kind)] ?: (auto && !kind.slow)

    fun with(device: String, kind: LinkKind, on: Boolean): LinkPicks =
        copy(choices = choices + (key(device, kind) to on))

    fun without(device: String, kind: LinkKind): LinkPicks = copy(choices = choices - key(device, kind))

    /** The links chosen by hand. */
    val chosen: List<Pair<String, LinkKind>>
        get() = choices.keys.sorted().mapNotNull { k ->
            LinkKind.entries.firstOrNull { it.name == k.substringBefore('|') }?.let { k.substringAfter('|') to it }
        }

    companion object {
        fun key(device: String, kind: LinkKind) = "${kind.name}|$device"
    }
}
