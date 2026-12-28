@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.AppConfig
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.Exit
import com.faxe.bondtun.ServerLink
import com.faxe.bondtun.Tunnel

/** Adds (or refreshes) every location in a pasted block; returns how many. */
fun addLocations(found: List<Exit>): Int {
    if (found.isEmpty()) return 0
    ConfigStore.update { c ->
        var exits = c.exits
        var first: String? = null
        for (e in found) {
            val i = exits.indexOfFirst { it.host == e.host && it.port == e.port }
            val merged = if (i >= 0) {
                val old = exits[i]
                // keep a name you gave it, unless the server named it
                e.copy(
                    id = old.id,
                    name = if (e.name == e.host) old.name else e.name,
                    flag = if (e.flag == "🌐") old.flag else e.flag,
                )
            } else {
                e
            }
            exits = if (i >= 0) exits.toMutableList().also { it[i] = merged } else exits + merged
            if (first == null) first = merged.id
        }
        c.copy(exits = exits, activeExit = c.activeExit ?: first)
    }
    return found.size
}

@Composable
fun LocationsScreen() {
    val config by ConfigStore.config.collectAsState()
    val link by UiEvents.pendingLink.collectAsState()
    var adding by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf<Exit?>(null) }
    var deleting by remember { mutableStateOf<Exit?>(null) }
    val current = config.currentExit

    LaunchedEffect(link) {
        if (link != null) adding = true
    }

    Screen(
        "Location",
        "Pick where your traffic comes out. You always bond to your own server; countries go on from there.",
    ) {
        Panel("Locations", footer = "Switching while on reconnects through the new location.") {
            if (config.exits.isEmpty()) {
                ActionRow(
                    "No locations yet",
                    "On the server run the Bondtun locations script, or  mqvpn-server-info, and paste what it prints.",
                )
            }
            config.exits.forEachIndexed { i, e ->
                if (i > 0) RowDivider()
                LocationRow(
                    e,
                    selected = e.id == current?.id,
                    onSelect = { choose(config, e) },
                    onRename = { renaming = e },
                    onDelete = { deleting = e },
                )
            }
            RowDivider()
            ActionRow("Add from links", "Paste one link or the whole block", titleColor = Accent, onClick = { adding = true })
        }

        val choices = config.backupChoices
        if (choices.isNotEmpty()) {
            Panel(
                "Backup server",
                footer = "Switching cuts calls and downloads for a moment. The server you leave becomes the backup, so the " +
                    "same button takes you back. To have Bondtun switch by itself when your server is down, turn that on " +
                    "in More → Switches.",
            ) {
                ChoiceRow("None", selected = config.backup == null) { ConfigStore.update { it.copy(backupExit = null) } }
                for (e in choices) {
                    ChoiceRow("${e.flag}  ${e.name}", "${e.host}:${e.port}", selected = e.id == config.backup?.id) {
                        ConfigStore.update { it.copy(backupExit = e.id) }
                    }
                }
                config.backup?.let { b ->
                    RowDivider()
                    ActionRow("Switch to ${b.name} now", titleColor = Accent, onClick = {
                        ConfigStore.update { it.usingBackup() }
                        Tunnel.reconnect("Switching to ${b.name}…")
                    })
                }
            }
        }
    }

    if (adding) {
        AddDialog(
            initial = link,
            onDismiss = {
                adding = false
                UiEvents.pendingLink.value = null
            },
        )
    }
    renaming?.let { e -> RenameDialog(e, onDismiss = { renaming = null }) }
    deleting?.let { e ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text("Delete ${e.name}?") },
            text = { Text("You can add it again from its link.") },
            confirmButton = {
                TextButton(onClick = {
                    ConfigStore.update { c ->
                        c.copy(
                            exits = c.exits.filterNot { it.id == e.id },
                            activeExit = if (c.activeExit == e.id) null else c.activeExit,
                        )
                    }
                    deleting = null
                }) { Text("Delete", color = Bad) }
            },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("Cancel") } },
        )
    }
}

private fun choose(config: AppConfig, e: Exit) {
    if (e.id == config.currentExit?.id) return
    ConfigStore.update { it.copy(activeExit = e.id) }
    Tunnel.reconnect("Switching to ${e.name}…")
}

@Composable
private fun LocationRow(e: Exit, selected: Boolean, onSelect: () -> Unit, onRename: () -> Unit, onDelete: () -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .clickable(onClick = onSelect)
            .padding(start = 8.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        RadioButton(selected = selected, onClick = null)
        Text(e.flag, style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(start = 6.dp, end = 10.dp))
        Column(Modifier.weight(1f)) {
            Text(e.name, style = MaterialTheme.typography.bodyLarge, color = Ink)
            Text(
                if (e.relayed) "Through your server" else "${e.host}:${e.port}",
                style = MaterialTheme.typography.bodySmall,
                color = Dim,
            )
        }
        IconButton(onClick = onRename) { Icon(Icons.Filled.Edit, contentDescription = "Rename", tint = Dim) }
        IconButton(onClick = onDelete) { Icon(Icons.Filled.Delete, contentDescription = "Delete", tint = Dim) }
    }
}

@Composable
private fun AddDialog(initial: String?, onDismiss: () -> Unit) {
    val ctx = LocalContext.current
    var text by remember {
        mutableStateOf(initial ?: clipboardText(ctx)?.takeIf { it.contains("mqvpn://") } ?: "")
    }
    var error by remember { mutableStateOf<String?>(null) }
    val found = ServerLink.parseAll(text)
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add locations") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = text,
                    onValueChange = {
                        text = it
                        error = null
                    },
                    label = { Text("Server links (mqvpn://…)") },
                    minLines = 3,
                    maxLines = 6,
                    modifier = Modifier.fillMaxWidth(),
                )
                TextButton(onClick = { clipboardText(ctx)?.let { text = it } }) { Text("Paste") }
                Text(
                    when {
                        found.isEmpty() -> "Paste the link from  mqvpn-server-info, or the whole block the locations script prints."
                        else -> "Found: " + found.joinToString { "${it.flag} ${it.name}" }
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = Dim,
                )
                error?.let { Text(it, color = Bad, style = MaterialTheme.typography.bodySmall) }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                if (found.isEmpty()) {
                    error = "No server link found. It starts with mqvpn:// and includes key=…"
                } else {
                    addLocations(found)
                    onDismiss()
                }
            }) { Text(if (found.size > 1) "Add ${found.size}" else "Add") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
private fun RenameDialog(exit: Exit, onDismiss: () -> Unit) {
    var name by remember { mutableStateOf(exit.name) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Rename") },
        text = {
            OutlinedTextField(
                value = name,
                onValueChange = { name = it.take(24) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            TextButton(
                enabled = name.isNotBlank(),
                onClick = {
                    ConfigStore.update { c ->
                        c.copy(exits = c.exits.map { if (it.id == exit.id) it.copy(name = name.trim()) else it })
                    }
                    onDismiss()
                },
            ) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}
