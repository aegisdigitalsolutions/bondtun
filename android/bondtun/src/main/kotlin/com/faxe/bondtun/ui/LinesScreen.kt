@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.LinesConfig
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.Tunnel
import java.security.SecureRandom

private fun editLines(change: (LinesConfig) -> LinesConfig) {
    ConfigStore.update { it.copy(lines = change(it.lines)) }
}

/** 20 letters and digits, easy to read out and type on the iPhones. */
private fun newTeamKey(): String {
    val alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
    val rnd = SecureRandom()
    return (1..20).map { alphabet[rnd.nextInt(alphabet.length)] }.joinToString("")
}

@Composable
fun LinesScreen() {
    val config by ConfigStore.config.collectAsState()
    val share by ShareService.state.collectAsState()
    val ctx = LocalContext.current
    val lines = config.lines

    var key by remember(lines.teamKey) { mutableStateOf(lines.teamKey) }
    var name by remember(lines.deviceName) { mutableStateOf(lines.deviceName) }

    Screen("Lines", "The connections this phone bonds, and the ones it lends to your other devices.") {
        Panel(
            "This phone's lines",
            footer = "Both on = bonded: every connection can use both lines at once. If Cellular never shows up " +
                "on Home while you're on Wi-Fi, turn on Settings → Developer options → Mobile data always active.",
        ) {
            ToggleRow(
                "Wi-Fi",
                "The Wi-Fi this phone is joined to.",
                checked = lines.wifi,
                enabled = lines.cellular || !lines.wifi,
            ) { on ->
                editLines { it.copy(wifi = on) }
                Tunnel.reconnect(if (on) "Adding Wi-Fi…" else "Dropping Wi-Fi…")
            }
            RowDivider()
            ToggleRow(
                "Cellular",
                "This phone's own mobile data.",
                checked = lines.cellular,
                enabled = lines.wifi || !lines.cellular,
            ) { on ->
                editLines { it.copy(cellular = on) }
                Tunnel.reconnect(if (on) "Adding cellular…" else "Dropping cellular…")
            }
        }

        Panel(
            "Share with your other devices",
            footer = "Your iPhones and iPad find this phone on the same Wi-Fi or on its hotspot, and add its " +
                "lines next to their own. They need the same team key. Sharing keeps running when the tunnel is off.",
        ) {
            ToggleRow(
                "Share this phone's lines",
                if (lines.teamKey.isBlank()) "Enter the team key below first." else "Listens on UDP port ${ShareService.PORT}.",
                checked = lines.share,
                enabled = lines.teamKey.isNotBlank(),
            ) { on ->
                editLines { it.copy(share = on) }
                ShareService.sync(ctx)
            }
            RowDivider()
            ToggleRow(
                "Lend cellular",
                "The line your other devices don't have. Usually what you want.",
                checked = lines.shareCellular,
            ) { on -> editLines { it.copy(shareCellular = on) } }
            RowDivider()
            ToggleRow(
                "Lend Wi-Fi",
                "Only helps devices that aren't on the same Wi-Fi.",
                checked = lines.shareWifi,
            ) { on -> editLines { it.copy(shareWifi = on) } }
        }

        Panel(
            "Team key",
            footer = "Must match Lines → Team key on the iPhones and iPad. Anyone with it can use your lines, " +
                "so treat it like a password. A new key means entering it on the other devices too.",
        ) {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 10.dp)) {
                OutlinedTextField(
                    value = key,
                    onValueChange = { key = it.trim() },
                    label = { Text("Team key") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(onClick = { clipboardText(ctx)?.trim()?.let { key = it } }) { Text("Paste") }
                    TextButton(onClick = { key = newTeamKey() }) { Text("New key") }
                    TextButton(
                        onClick = {
                            editLines { it.copy(teamKey = key, share = if (key.isBlank()) false else it.share) }
                            ShareService.sync(ctx)
                        },
                        enabled = key != lines.teamKey,
                    ) { Text("Save") }
                }
            }
        }

        Panel("This phone's name", footer = "Shown on the other devices as “$name cell”. Keep it short.") {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 10.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it.take(12) },
                    label = { Text("Name") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                TextButton(
                    onClick = {
                        editLines { it.copy(deviceName = name.trim().ifEmpty { "S26" }) }
                        ShareService.sync(ctx)
                    },
                    enabled = name != lines.deviceName,
                ) { Text("Save") }
            }
        }

        if (lines.share) {
            val st = share.stats
            Panel("Sharing status") {
                ActionRow(
                    if (share.running) "Running" else "Not running",
                    share.error ?: if (share.running) "Listening on ${st.addr}" else "Starting…",
                    titleColor = if (share.running) Accent else Warn,
                )
                RowDivider()
                ActionRow(
                    "Lines it can lend now",
                    buildList {
                        if (share.haveCell) add("cellular")
                        if (share.haveWifi) add("Wi-Fi")
                    }.joinToString(" and ").ifEmpty { "none: check Wi-Fi and mobile data" },
                )
                RowDivider()
                ActionRow(
                    "Devices using it",
                    if (st.devices.isEmpty()) "none yet" else st.devices.joinToString(),
                    value = "${st.flows} flows",
                )
                RowDivider()
                ActionRow("Cellular", "sent ${formatBytes(st.cellUp)} · received ${formatBytes(st.cellDown)}")
                RowDivider()
                ActionRow("Wi-Fi", "sent ${formatBytes(st.wifiUp)} · received ${formatBytes(st.wifiDown)}")
                if (st.refused > 0) {
                    RowDivider()
                    ActionRow(
                        "Refused ${st.refused} requests",
                        "A device tried with a different team key.",
                        titleColor = Warn,
                    )
                }
            }
        }
    }
}
