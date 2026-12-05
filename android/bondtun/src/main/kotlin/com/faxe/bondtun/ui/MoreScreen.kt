@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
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
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.EventLog
import com.mqvpn.sdk.core.MqvpnSdk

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
    val ctx = LocalContext.current
    var showLicenses by remember { mutableStateOf(false) }
    var showLog by remember { mutableStateOf(false) }
    val log by EventLog.entries.collectAsState()
    val unrestricted =
        ctx.getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(ctx.packageName) == true

    Screen("More", "The S26 runs one fixed, tested setup. Your iPhones choose modes; this phone just bonds and shares.") {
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
            "Always-on and kill switch",
            footer = "To keep Bondtun on after a restart: tap the gear next to Bondtun and turn on Always-on VPN. " +
                "Block connections without VPN also stops every app whenever the tunnel is down.",
        ) {
            ActionRow("Open Android VPN settings", value = "Open", onClick = {
                startScreen(ctx, Intent(Settings.ACTION_VPN_SETTINGS))
            })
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
        val text = log.joinToString("\n").ifEmpty { "Nothing yet. Turn Bondtun on, then come back." }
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
