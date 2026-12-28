// Every device around, every link to it, and a switch on each: like the
// Bluetooth menu. Separate from the VPN switch and the profile.
package com.faxe.bondtun.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.Settings
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.platform.LocalContext
import com.faxe.bondtun.Links
import com.faxe.bondtun.ProfileStore
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.Tunnel
import com.faxe.bondtun.borrowCellular
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.teamKey
import com.mqvpn.sdk.core.borrow.Borrowing
import com.mqvpn.sdk.core.borrow.FoundLink
import com.mqvpn.sdk.core.borrow.LinkKind
import com.mqvpn.sdk.core.borrow.LinkPicks
import com.mqvpn.sdk.core.model.MqvpnState

/** A link on the screen; [found] is null for one chosen before that isn't here now. */
private class LinkRow(val device: String, val kind: LinkKind, val found: FoundLink?)

@Composable
fun LinksScreen(openProfile: () -> Unit) {
    val context = LocalContext.current
    val profile by ProfileStore.profile.collectAsState()
    val picks by Links.picks.collectAsState()
    val found by Borrowing.found.collectAsState()
    val state by Tunnel.state.collectAsState()
    val live by Tunnel.live.collectAsState()
    val share by ShareService.state.collectAsState()
    val values = profile.values
    val borrowing = values.borrowCellular && values.teamKey.isNotBlank()

    fun open(action: String) {
        try {
            context.startActivity(Intent(action))
        } catch (e: ActivityNotFoundException) {
            context.startActivity(Intent(Settings.ACTION_SETTINGS))
        }
    }

    Screen("Links", "Your other devices, and which of their lines this phone uses.") {
        if (live.lanes.isNotEmpty() || share.running) {
            Panel("Now") {
                val total = live.lanes.sumOf { it.downBps + it.upBps }
                live.lanes.forEachIndexed { i, lane ->
                    if (i > 0) RowDivider()
                    LaneRow(lane, if (total > 0) ((lane.downBps + lane.upBps) / total).toFloat() else 0f)
                }
                if (share.running) {
                    if (live.lanes.isNotEmpty()) RowDivider()
                    ActionRow("Lent to other devices", "↓ ${formatBps(share.lentDownBps)}   ↑ ${formatBps(share.lentUpBps)}")
                }
            }
        }
        Panel(footer = "Turning the first switch on or off reconnects once. Links apply without reconnecting. Bluetooth and cables always wait for you to switch them on.") {
            ToggleRow(
                "Use my other devices' lines",
                "Their cellular joins this phone's own lines.",
                checked = values.borrowCellular,
            ) { ProfileStore.set(K.borrowCellular, if (it) "true" else null) }
            RowDivider()
            ToggleRow(
                "Use new links by themselves",
                "Off: only the links you switch on below.",
                checked = picks.auto,
            ) { on -> Links.change { it.copy(auto = on) } }
            if (values.teamKey.isBlank()) {
                RowDivider()
                ActionRow("Links need the team key", "Profile → Team key", titleColor = Warn, onClick = openProfile)
            }
        }

        val devices = rows(found, picks).groupBy { it.device }.toSortedMap()
        val lines = (
            listOf(LinkPicks.WIFI, LinkPicks.CELLULAR) + devices.keys.map { LinkPicks.device(it) } +
                listOfNotNull(picks.main, picks.backup)
            ).distinct()
        Panel(
            "Main line",
            footer = "All together is the fastest setup. With a main line, only that one carries traffic, and the backup takes over when it fails. Another device's line also needs its link switched on below. A change reconnects once.",
        ) {
            ChoiceRow("All together", "Every line carries traffic.", selected = picks.main == null) {
                Links.change { it.copy(main = null, backup = null) }
            }
            for (line in lines) {
                ChoiceRow(lineTitle(line), selected = picks.main == line) {
                    Links.change { it.copy(main = line, backup = it.backup.takeIf { b -> b != line }) }
                }
            }
        }
        if (picks.main != null) {
            Panel("Backup line", footer = "With one line picked, the others aren't used.") {
                ChoiceRow("Any other line", selected = picks.backup == null) { Links.change { it.copy(backup = null) } }
                for (line in lines.filter { it != picks.main }) {
                    ChoiceRow(lineTitle(line), selected = picks.backup == line) { Links.change { it.copy(backup = line) } }
                }
            }
        }

        if (borrowing && found.isEmpty()) {
            Panel {
                if (state is MqvpnState.Connected) {
                    ActionRow("Looking for devices on every link…", "On the iPhone: connect Bondtun and turn on Lines → Share this device's cellular.")
                } else {
                    ActionRow("Connect to look for devices")
                }
            }
        }
        for ((device, links) in devices) {
            Panel(device) {
                links.forEachIndexed { i, l ->
                    if (i > 0) RowDivider()
                    ToggleRow(title(l.kind), detail(l, picks, links), checked = picks.uses(l.device, l.kind)) { on ->
                        Links.change { it.with(l.device, l.kind, on) }
                    }
                    if (l.found == null) {
                        ActionRow("Forget this link", titleColor = Dim) { Links.change { it.without(l.device, l.kind) } }
                    }
                }
            }
        }

        Panel(
            "Step 1: Bluetooth",
            footer = "Turn on Bluetooth tethering here first, then connect each device to this phone in its Bluetooth settings. Bluetooth is slow and can hold back downloads.",
        ) {
            ActionRow("Bluetooth settings") { open(Settings.ACTION_BLUETOOTH_SETTINGS) }
        }
        Panel(
            "Step 2: Hotspot",
            footer = "Then turn on this phone's hotspot and join it from the iPhones and iPad. The connections are made in the system settings; Android doesn't let apps make them. Two links to one device are still one line, so one is used and the other is its backup.",
        ) {
            ActionRow("Hotspot and tethering settings") { open("android.settings.TETHER_SETTINGS") }
        }
    }
}

private fun lineTitle(line: String): String = when (line) {
    LinkPicks.WIFI -> "Wi-Fi"
    LinkPicks.CELLULAR -> "Cellular"
    else -> LinkPicks.deviceOf(line) ?: line
}

private fun rows(found: List<FoundLink>, picks: LinkPicks): List<LinkRow> {
    val here = found.map { LinkRow(it.device, it.kind, it) }
    val away = picks.chosen.filter { (d, k) -> found.none { it.device == d && it.kind == k } }.map { (d, k) -> LinkRow(d, k, null) }
    return (here + away).sortedBy { it.kind }
}

private fun title(kind: LinkKind) = when (kind) {
    LinkKind.WIFI -> "Over Wi-Fi"
    LinkKind.HOTSPOT -> "On this phone's hotspot"
    LinkKind.BLUETOOTH -> "Over Bluetooth"
    LinkKind.CABLE -> "Over a cable"
}

private fun detail(l: LinkRow, picks: LinkPicks, all: List<LinkRow>): String = when {
    l.found == null -> "Not here now"
    !picks.uses(l.device, l.kind) -> "Here, not used"
    l.found.inUse -> "In use"
    !l.found.shares -> "Here, but shares no cellular right now"
    all.any { it.found?.inUse == true } -> "Backup"
    else -> "Waiting"
}
