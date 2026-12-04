@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.InetAddresses
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.DnsPreset
import com.faxe.bondtun.EngineConfig
import com.faxe.bondtun.EventLog
import com.faxe.bondtun.PacketSize
import com.mqvpn.sdk.core.MqvpnSdk

private fun editEngine(change: (EngineConfig) -> EngineConfig) {
    ConfigStore.update { it.copy(engine = change(it.engine)) }
}

private fun startScreen(ctx: Context, intent: Intent) {
    runCatching { ctx.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
}

@SuppressLint("BatteryLife")
private fun askUnrestricted(ctx: Context) {
    startScreen(ctx, Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${ctx.packageName}")))
}

private fun appVersion(ctx: Context): String =
    runCatching { ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName }.getOrNull() ?: "?"

@Composable
fun MoreScreen() {
    val config by ConfigStore.config.collectAsState()
    val ctx = LocalContext.current
    val engine = config.engine
    var newDns by remember { mutableStateOf("") }
    var showLicenses by remember { mutableStateOf(false) }
    var showLog by remember { mutableStateOf(false) }
    val log by EventLog.entries.collectAsState()
    val unrestricted =
        ctx.getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(ctx.packageName) == true

    Screen("More", "DNS, packet size, engine options and Android settings.") {
        Panel(
            "DNS",
            footer = "Lookups go through the tunnel to these servers, in order. Up to 8. If Android's " +
                "Private DNS (Settings → Connections → More connection settings) is set to a hostname, " +
                "Android uses that instead; set it to Off to use this list.",
        ) {
            engine.dns.forEachIndexed { i, server ->
                if (i > 0) RowDivider()
                Row(
                    Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(server, style = MaterialTheme.typography.bodyLarge, color = Ink, modifier = Modifier.weight(1f))
                    IconButton(onClick = { editEngine { e -> e.copy(dns = e.dns.filterIndexed { j, _ -> j != i }) } }) {
                        Icon(Icons.Filled.Delete, contentDescription = "Remove", tint = Dim)
                    }
                }
            }
            if (engine.dns.size < 8) {
                RowDivider()
                Row(
                    Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    val ok = InetAddresses.isNumericAddress(newDns.trim()) && newDns.trim() !in engine.dns
                    OutlinedTextField(
                        value = newDns,
                        onValueChange = { newDns = it.trim() },
                        label = { Text("Add a server, e.g. 9.9.9.9") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        enabled = ok,
                        onClick = {
                            editEngine { e -> e.copy(dns = e.dns + newDns.trim()) }
                            newDns = ""
                        },
                    ) { Text("Add") }
                }
            }
            RowDivider()
            ToggleRow(
                "DNS boost",
                "Every lookup goes out on every line at once; the fastest answer wins.",
                checked = engine.dnsBoost,
            ) { on -> editEngine { it.copy(dnsBoost = on) } }
        }

        Panel("DNS presets", footer = "Replaces the list above.") {
            DnsPreset.entries.forEachIndexed { i, p ->
                if (i > 0) RowDivider()
                ChoiceRow(p.title, p.servers.joinToString(", "), selected = engine.dns == p.servers) {
                    editEngine { it.copy(dns = p.servers) }
                }
            }
        }

        Panel("Packet size") {
            PacketSize.entries.forEachIndexed { i, p ->
                if (i > 0) RowDivider()
                ChoiceRow(p.title, p.detail, selected = engine.packetSize == p) {
                    editEngine { it.copy(packetSize = p) }
                }
            }
        }

        Panel("Engine", footer = "Changes here apply on the next connect.") {
            ToggleRow(
                "Smooth reordering",
                "Puts packets that arrive out of order across lines back in order. Off in Calls mode.",
                checked = engine.reorder,
            ) { on -> editEngine { it.copy(reorder = on) } }
            RowDivider()
            ToggleRow(
                "TCP lane",
                "Carries downloads and uploads on a stream lane when that is faster.",
                checked = engine.hybridTcp,
            ) { on -> editEngine { it.copy(hybridTcp = on) } }
            RowDivider()
            ToggleRow(
                "Local network stays outside",
                "Printers, casting and this phone's hotspot keep working while connected.",
                checked = engine.lanBypass,
            ) { on -> editEngine { it.copy(lanBypass = on) } }
        }

        Panel(
            "Always-on and kill switch",
            footer = "For a full kill switch: tap the gear next to Bondtun, turn on Always-on VPN and Block " +
                "connections without VPN. Android then blocks every app whenever the tunnel is down.",
        ) {
            ActionRow("Open Android VPN settings", value = "Open", onClick = {
                startScreen(ctx, Intent(Settings.ACTION_VPN_SETTINGS))
            })
        }

        Panel(
            "Battery",
            footer = "Samsung puts apps to sleep. Unrestricted keeps bonding and sharing running with the screen off.",
        ) {
            ActionRow(
                if (unrestricted) "Unrestricted" else "Restricted by battery saving",
                if (unrestricted) "Bondtun can run in the background." else "Tap to let Bondtun run in the background.",
                titleColor = if (unrestricted) Accent else Warn,
                onClick = if (unrestricted) null else ({ askUnrestricted(ctx) }),
            )
        }

        Panel(
            "Log",
            footer = "What Bondtun and the engine did since the app started. If something doesn't work, " +
                "Copy and paste it to whoever is helping you. It never includes your server key.",
        ) {
            ActionRow("Show log", value = "${log.size} lines", onClick = { showLog = true })
        }

        Panel("About") {
            ActionRow("Bondtun", value = appVersion(ctx))
            RowDivider()
            ActionRow("Engine", value = runCatching { MqvpnSdk.getVersion() }.getOrDefault("mqvpn"))
            RowDivider()
            ActionRow("Open-source licenses", value = "View", onClick = { showLicenses = true })
        }
    }

    if (showLog) {
        val text = log.joinToString("\n").ifEmpty { "Nothing yet. Tap Connect on Home, then come back." }
        AlertDialog(
            onDismissRequest = { showLog = false },
            title = { Text("Log") },
            text = {
                Column(Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState())) {
                    Text(text, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val cm = ctx.getSystemService(ClipboardManager::class.java)
                    cm?.setPrimaryClip(ClipData.newPlainText("Bondtun log", text))
                    showLog = false
                }) { Text("Copy") }
            },
            dismissButton = { TextButton(onClick = { showLog = false }) { Text("Close") } },
        )
    }

    if (showLicenses) {
        val text = remember { licenseText(ctx) }
        AlertDialog(
            onDismissRequest = { showLicenses = false },
            title = { Text("Licenses") },
            text = {
                Column(
                    Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(text, style = MaterialTheme.typography.bodySmall)
                }
            },
            confirmButton = { TextButton(onClick = { showLicenses = false }) { Text("Close") } },
        )
    }
}

private fun licenseText(ctx: Context): String {
    val head = "Bondtun uses the mqvpn engine (Apache-2.0), xquic (Apache-2.0), BoringSSL, lwIP (BSD) " +
        "and the Go runtime (BSD). Full texts:\n\n"
    val files = runCatching { ctx.assets.list("licenses")?.sorted() }.getOrNull().orEmpty()
    if (files.isEmpty()) return head + "(not included in this build)"
    return head + files.joinToString("\n\n") { f ->
        val body = runCatching { ctx.assets.open("licenses/$f").bufferedReader().use { it.readText() } }.getOrDefault("")
        "── ${f.removeSuffix(".txt")} ──\n$body"
    }
}
