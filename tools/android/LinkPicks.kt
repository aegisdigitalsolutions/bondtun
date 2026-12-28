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

/** What a line is for, with a main line picked ([LinkPicks.role]). */
enum class LineRole { TOGETHER, MAIN, BACKUP, OFF }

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
    /** The line that carries everything while it works ([WIFI], [CELLULAR] or [device]); null: all lines together. */
    val main: String? = null,
    /** The line that waits for it to fail; null: every other line does. */
    val backup: String? = null,
) {
    /**
     * Bluetooth is not borrowed over by itself: its internet joins as a line of
     * its own already ([Lines] bluetooth), without the other phone's app.
     */
    fun uses(device: String, kind: LinkKind): Boolean =
        choices[key(device, kind)] ?: (auto && !kind.slow)

    fun with(device: String, kind: LinkKind, on: Boolean): LinkPicks =
        copy(choices = choices + (key(device, kind) to on))

    fun without(device: String, kind: LinkKind): LinkPicks = copy(choices = choices - key(device, kind))

    /** Whether lines that can't be picked here (Bluetooth internet) may be used: not with both a main and a backup line picked. */
    val usesOtherLines: Boolean get() = main == null || backup == null || backup == main

    fun role(line: String): LineRole = when {
        main == null -> LineRole.TOGETHER
        line == main -> LineRole.MAIN
        backup == null || backup == main || line == backup -> LineRole.BACKUP
        // both are other devices: this phone's own lines still stand by, so it is
        // never left without one (and only they can bring the tunnel up)
        own(line) && !own(main) && !own(backup) -> LineRole.BACKUP
        else -> LineRole.OFF
    }

    /** The links chosen by hand. */
    val chosen: List<Pair<String, LinkKind>>
        get() = choices.keys.sorted().mapNotNull { k ->
            LinkKind.entries.firstOrNull { it.name == k.substringBefore('|') }?.let { k.substringAfter('|') to it }
        }

    companion object {
        const val WIFI = "wifi"
        const val CELLULAR = "cellular"
        private const val DEVICE = "device|"

        /** Another device's line, by that device's name. */
        fun device(name: String) = DEVICE + name

        /** The device's name; null for this phone's own lines. */
        fun deviceOf(line: String): String? = if (line.startsWith(DEVICE)) line.removePrefix(DEVICE) else null

        private fun own(line: String) = deviceOf(line) == null

        fun key(device: String, kind: LinkKind) = "${kind.name}|$device"
    }
}
