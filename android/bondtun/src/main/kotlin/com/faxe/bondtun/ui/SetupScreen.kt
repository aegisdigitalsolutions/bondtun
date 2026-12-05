@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.LinesConfig
import com.faxe.bondtun.ShareService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.security.SecureRandom
import java.util.Locale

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
fun SetupScreen() {
    val config by ConfigStore.config.collectAsState()
    val share by ShareService.state.collectAsState()
    val ctx = LocalContext.current
    val lines = config.lines
    var picking by remember { mutableStateOf(false) }
    var key by remember(lines.teamKey) { mutableStateOf(lines.teamKey) }
    var name by remember(lines.deviceName) { mutableStateOf(lines.deviceName) }

    if (picking) {
        AppPicker(
            initial = config.skipApps.toSet(),
            onDone = { chosen ->
                ConfigStore.update { it.copy(skipApps = chosen.sorted()) }
                picking = false
            },
            onCancel = { picking = false },
        )
        return
    }

    Screen("Setup", "Set once. The switch on Home does the rest; your iPhones pick their own modes.") {
        Panel(
            "Team key",
            footer = "The same key as Lines → Team key on the iPhones and iPad. It lets them use this phone's lines; " +
                "anyone with it can, so treat it like a password.",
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
                            editLines { it.copy(teamKey = key) }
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

        Panel(
            "Lines",
            footer = "Both on = bonded. If Cellular never shows on Home while you're on Wi-Fi, turn on " +
                "Settings → Developer options → Mobile data always active.",
        ) {
            ToggleRow(
                "Wi-Fi",
                "Bond the Wi-Fi this phone is joined to.",
                checked = lines.wifi,
                enabled = lines.cellular || !lines.wifi,
            ) { on -> editLines { it.copy(wifi = on) } }
            RowDivider()
            ToggleRow(
                "Cellular",
                "Bond this phone's mobile data.",
                checked = lines.cellular,
                enabled = lines.wifi || !lines.cellular,
            ) { on -> editLines { it.copy(cellular = on) } }
            RowDivider()
            ToggleRow(
                "Lend Wi-Fi too",
                "Cellular is always lent. Wi-Fi only helps devices that aren't on the same Wi-Fi.",
                checked = lines.shareWifi,
            ) { on -> editLines { it.copy(shareWifi = on) } }
        }

        Panel(
            "Apps that skip the VPN",
            footer = "Banking, payment and carrier apps that refuse VPNs use this phone's normal connection.",
        ) {
            ActionRow(
                if (config.skipApps.isEmpty()) "None" else "${config.skipApps.size} apps",
                "Tap to choose",
                value = "Choose",
                onClick = { picking = true },
            )
        }

        if (share.running || share.error != null) {
            val st = share.stats
            Panel("Sharing status") {
                ActionRow(
                    if (share.running) "Running" else "Not running",
                    share.error ?: "Listening on ${st.addr}",
                    titleColor = if (share.running) Accent else Warn,
                )
                RowDivider()
                ActionRow(
                    "Lines it can lend now",
                    buildList {
                        if (share.haveCell) add("cellular")
                        if (share.haveWifi && lines.shareWifi) add("Wi-Fi")
                    }.joinToString(" and ").ifEmpty { "none: check mobile data" },
                )
            }
        }
    }
}

// MARK: the app picker

private data class AppEntry(val pkg: String, val label: String)

private fun launchableApps(ctx: Context): List<AppEntry> {
    val pm = ctx.packageManager
    val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
    @Suppress("DEPRECATION")
    val found = pm.queryIntentActivities(launcher, 0)
    return found
        .map { AppEntry(it.activityInfo.packageName, it.loadLabel(pm).toString()) }
        .filter { it.pkg != ctx.packageName }
        .distinctBy { it.pkg }
        .sortedBy { it.label.lowercase(Locale.US) }
}

@Composable
private fun AppPicker(initial: Set<String>, onDone: (Set<String>) -> Unit, onCancel: () -> Unit) {
    val ctx = LocalContext.current
    var chosen by remember { mutableStateOf(initial) }
    var query by remember { mutableStateOf("") }
    val apps by produceState<List<AppEntry>?>(initialValue = null) {
        value = withContext(Dispatchers.IO) { launchableApps(ctx) }
    }

    Column(Modifier.fillMaxSize().padding(horizontal = 16.dp, vertical = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(
                    "Apps that skip the VPN",
                    style = MaterialTheme.typography.titleLarge,
                    fontWeight = FontWeight.Bold,
                    color = Ink,
                )
                Text("${chosen.size} chosen", style = MaterialTheme.typography.bodySmall, color = Dim)
            }
            TextButton(onClick = onCancel) { Text("Cancel") }
            TextButton(onClick = { onDone(chosen) }) { Text("Done") }
        }
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            label = { Text("Search") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
        )
        val list = apps
        val q = query.trim().lowercase(Locale.US)
        val shown = (list ?: emptyList())
            .filter { q.isEmpty() || it.label.lowercase(Locale.US).contains(q) || it.pkg.contains(q) }
            .sortedBy { it.pkg !in initial }
        if (list == null) {
            Text("Loading apps…", color = Dim, modifier = Modifier.padding(16.dp))
        }
        LazyColumn(Modifier.fillMaxSize()) {
            items(shown, key = { it.pkg }) { app ->
                val on = app.pkg in chosen
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clickable { chosen = if (on) chosen - app.pkg else chosen + app.pkg }
                        .padding(vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    AppIcon(app.pkg)
                    Spacer(Modifier.width(12.dp))
                    Column(Modifier.weight(1f)) {
                        Text(app.label, style = MaterialTheme.typography.bodyLarge, color = Ink)
                        Text(app.pkg, style = MaterialTheme.typography.bodySmall, color = Dim)
                    }
                    Checkbox(
                        checked = on,
                        onCheckedChange = { chosen = if (it) chosen + app.pkg else chosen - app.pkg },
                    )
                }
            }
        }
    }
}

@Composable
private fun AppIcon(pkg: String) {
    val ctx = LocalContext.current
    val icon by produceState<ImageBitmap?>(null, pkg) {
        value = withContext(Dispatchers.IO) {
            runCatching { ctx.packageManager.getApplicationIcon(pkg).toBitmap(96, 96).asImageBitmap() }.getOrNull()
        }
    }
    val bmp = icon
    if (bmp != null) {
        Image(bmp, contentDescription = null, modifier = Modifier.size(36.dp))
    } else {
        Box(Modifier.size(36.dp))
    }
}
