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

/**
 * Who pulls from whom, between this phone and another device. Each device keeps
 * its own: a line is lent only while the other one wants it too.
 */
enum class Direction(val pulls: Boolean, val lends: Boolean) {
    /** Each may use the other's lines. */
    BOTH(true, true),
    /** Only this phone uses the other's. */
    PULL(true, false),
    /** Only the other one uses this phone's. */
    LEND(false, true),
    OFF(false, false),
}

/** Another device found on a link, and whether its line is in use there. */
data class FoundLink(
    val device: String,
    val kind: LinkKind,
    /** It has cellular to share right now. */
    val shares: Boolean,
    val inUse: Boolean,
    /** It was told not to lend to this phone. */
    val refusesUs: Boolean = false,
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
    /** Who pulls from whom, by device name; one that isn't here: both ways. */
    val directions: Map<String, Direction> = emptyMap(),
    /** Lines to fill first (1) or last (-1) while all work together (a line name, as in [main]); one that isn't here: normal. */
    val priorities: Map<String, Int> = emptyMap(),
) {
    /**
     * The switch on one link. Bluetooth is not borrowed over by itself: its internet joins as a line of
     * its own already ([Lines] bluetooth), without the other phone's app.
     */
    fun isOn(device: String, kind: LinkKind): Boolean =
        choices[key(device, kind)] ?: (auto && !kind.slow)

    /** Whether this phone may pull from [device] over this link. */
    fun uses(device: String, kind: LinkKind): Boolean = direction(device).pulls && isOn(device, kind)

    fun direction(device: String): Direction = directions[device] ?: Direction.BOTH

    fun with(device: String, way: Direction): LinkPicks =
        copy(directions = if (way == Direction.BOTH) directions - device else directions + (device to way))

    /** The devices this phone's lines are not lent to, one per line (core.Lender.SetBlocked). */
    val notLentTo: String
        get() = directions.filterValues { !it.lends }.keys.map(::wireName).sorted().joinToString("\n")

    /** 1 first, 0 normal, -1 last. Only while all lines work together: with a main line that one carries everything. */
    fun priority(line: String): Int = if (main == null) priorities[line] ?: 0 else 0

    fun withPriority(line: String, level: Int): LinkPicks =
        copy(priorities = if (level == 0) priorities - line else priorities + (line to level))

    /** The same for the engine's line [iface] ("wifi-123", "cellular-456", "iPhone cell"). Bluetooth internet has none: it is an extra line of its own. */
    fun priorityOf(iface: String): Int = when {
        BorrowPolicy.isBorrowed(iface) -> priorities.keys
            .firstOrNull { line -> deviceOf(line)?.let { BorrowPolicy.label(it, it) } == iface }?.let(::priority) ?: 0
        iface.startsWith("wifi") -> priority(WIFI)
        iface.startsWith("cell") -> priority(CELLULAR)
        else -> 0
    }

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

        /** A device name as it goes over the wire: at most 31 bytes, whole characters (LinkPicks.swift and core.CutName). */
        fun wireName(name: String): String {
            val out = StringBuilder()
            var bytes = 0
            for (c in name.trim().codePoints()) {
                val s = String(Character.toChars(c))
                bytes += s.toByteArray().size
                if (bytes > 31) break
                out.append(s)
            }
            return out.toString()
        }

        fun key(device: String, kind: LinkKind) = "${kind.name}|$device"
    }
}
