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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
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
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.Rule
import com.faxe.bondtun.RuleKind
import com.faxe.bondtun.RulePresets
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale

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
fun RulesScreen() {
    val config by ConfigStore.config.collectAsState()
    var picking by remember { mutableStateOf(false) }
    var adding by remember { mutableStateOf(false) }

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

    Screen("Rules", "What skips the tunnel, and what gets extra protection.") {
        Panel(
            "Apps that skip the VPN",
            footer = "Banking, payment and carrier apps that refuse VPNs. They use this phone's normal " +
                "connection and never touch the tunnel. Ignored in Security mode.",
        ) {
            ActionRow(
                if (config.skipApps.isEmpty()) "None" else "${config.skipApps.size} apps",
                "Tap to choose",
                value = "Choose",
                onClick = { picking = true },
            )
        }

        Panel(
            "Rules",
            footer = "Go direct sends websites or addresses outside the tunnel. Call boost copies a port's " +
                "packets onto every line. Changes apply on the next connect.",
        ) {
            if (config.rules.isEmpty()) {
                ActionRow("No rules yet")
            }
            config.rules.forEachIndexed { i, rule ->
                if (i > 0) RowDivider()
                RuleRow(rule)
            }
            RowDivider()
            ActionRow("Add a rule", titleColor = Accent, onClick = { adding = true })
        }

        Panel("Ready-made", footer = "Adds only the rules you don't have yet.") {
            ActionRow(
                "Calling apps",
                "SIP 5060 and 5061, STUN 3478, Wi-Fi calling 4500: call boost",
                value = "Add",
                onClick = { addRules(RulePresets.calls) },
            )
            RowDivider()
            ActionRow(
                "US banks and payment sites",
                "Chase, Bank of America, Wells Fargo, PayPal, Venmo, Cash App and more: go direct",
                value = "Add",
                onClick = { addRules(RulePresets.banks) },
            )
        }
    }

    if (adding) {
        RuleDialog(onDismiss = { adding = false })
    }
}

private fun addRules(preset: List<Rule>) {
    ConfigStore.update { c ->
        val have = c.rules.map { it.kind to it.value.trim().lowercase(Locale.US) }.toSet()
        val fresh = preset.filter { (it.kind to it.value.lowercase(Locale.US)) !in have }
        c.copy(rules = c.rules + fresh)
    }
}

@Composable
private fun RuleRow(rule: Rule) {
    Row(
        Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp, top = 6.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(rule.value, style = MaterialTheme.typography.bodyLarge, color = if (rule.enabled) Ink else Dim)
            Text(
                "${rule.kind.tag} · ${rule.action.title}",
                style = MaterialTheme.typography.bodySmall,
                color = Dim,
            )
        }
        Switch(
            checked = rule.enabled,
            onCheckedChange = { on ->
                ConfigStore.update { c ->
                    c.copy(rules = c.rules.map { if (it.id == rule.id) it.copy(enabled = on) else it })
                }
            },
        )
        IconButton(onClick = {
            ConfigStore.update { c -> c.copy(rules = c.rules.filterNot { it.id == rule.id }) }
        }) {
            Icon(Icons.Filled.Delete, contentDescription = "Delete", tint = Dim)
        }
    }
}

@Composable
private fun RuleDialog(onDismiss: () -> Unit) {
    var kind by remember { mutableStateOf(RuleKind.DOMAIN_SUFFIX) }
    var value by remember { mutableStateOf("") }
    val problem = Rule.problem(kind, value)
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add a rule") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                RuleKind.entries.forEach { k ->
                    Row(
                        Modifier.fillMaxWidth().clickable { kind = k }.padding(vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        androidx.compose.material3.RadioButton(selected = kind == k, onClick = { kind = k })
                        Column {
                            Text(k.title, style = MaterialTheme.typography.bodyMedium)
                            Text(Rule.actionFor(k).title, style = MaterialTheme.typography.bodySmall, color = Dim)
                        }
                    }
                }
                OutlinedTextField(
                    value = value,
                    onValueChange = { value = it },
                    label = { Text(kind.title) },
                    placeholder = { Text(kind.placeholder) },
                    singleLine = true,
                    isError = value.isNotBlank() && problem != null,
                    modifier = Modifier.fillMaxWidth(),
                )
                Text(
                    if (value.isNotBlank() && problem != null) problem else kind.help,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (value.isNotBlank() && problem != null) Bad else Dim,
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = problem == null,
                onClick = {
                    val v = if (kind == RuleKind.IP_RANGE) value.trim() else value.trim().lowercase(Locale.US)
                    ConfigStore.update { c ->
                        c.copy(rules = c.rules + Rule(kind = kind, value = v, action = Rule.actionFor(kind)))
                    }
                    onDismiss()
                },
            ) { Text("Add") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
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
