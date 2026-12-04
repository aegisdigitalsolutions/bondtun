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
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.Exit
import com.faxe.bondtun.Tunnel
import com.mqvpn.sdk.core.MqvpnSdk
import com.mqvpn.sdk.core.model.LinkParse

/** Links copied out of a terminal arrive with quotes, spaces and line breaks. */
fun cleanLink(raw: String): String {
    val s = raw.filterNot { it.isWhitespace() || it == '"' || it == '\'' || it == '`' }
    val at = s.indexOf("mqvpn://")
    return if (at >= 0) s.substring(at) else s
}

/** The exit server in an mqvpn:// link, or what is wrong with the link. */
fun exitFromLink(raw: String, name: String): Pair<Exit?, String?> {
    val link = cleanLink(raw)
    if (!link.startsWith("mqvpn://")) return null to "That isn't a server link. It starts with mqvpn://"
    return when (val r = runCatching { MqvpnSdk.parseLink(link) }.getOrNull()) {
        is LinkParse.Ok -> Exit(
            name = name.trim().ifEmpty { r.link.host },
            host = r.link.host,
            port = r.link.port,
            key = r.link.authKey,
            pin = r.link.pin,
        ) to null
        is LinkParse.UnusableKey -> null to "The key in this link can't be used. Make a new link on the server."
        else -> null to "This link is damaged. Copy it again from the server (mqvpn-server-info)."
    }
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
        "Your exit server decides the address and location websites see. Add servers in other places to switch.",
    ) {
        Panel("Exit servers", footer = "Switching while connected reconnects through the new server.") {
            if (config.exits.isEmpty()) {
                ActionRow(
                    "No servers yet",
                    "On the server, run: mqvpn-server-info --host YOUR_IP:10020 and paste the link it prints.",
                )
            }
            config.exits.forEachIndexed { i, e ->
                if (i > 0) RowDivider()
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clickable {
                            if (e.id != current?.id) {
                                ConfigStore.update { it.copy(activeExit = e.id) }
                                Tunnel.reconnect("Switching to ${e.name}…")
                            }
                        }
                        .padding(start = 8.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RadioButton(selected = e.id == current?.id, onClick = null)
                    Column(Modifier.weight(1f).padding(start = 4.dp)) {
                        Text(e.name, style = MaterialTheme.typography.bodyLarge, color = Ink)
                        Text(
                            "${e.host}:${e.port}" + if (e.pin.isNotEmpty()) " · pinned" else "",
                            style = MaterialTheme.typography.bodySmall,
                            color = Dim,
                        )
                    }
                    IconButton(onClick = { renaming = e }) {
                        Icon(Icons.Filled.Edit, contentDescription = "Rename", tint = Dim)
                    }
                    IconButton(onClick = { deleting = e }) {
                        Icon(Icons.Filled.Delete, contentDescription = "Delete", tint = Dim)
                    }
                }
            }
            RowDivider()
            ActionRow("Add a server from its link", titleColor = Accent, onClick = { adding = true })
        }
    }

    if (adding) {
        AddExitDialog(
            initial = link,
            onDismiss = {
                adding = false
                UiEvents.pendingLink.value = null
            },
        )
    }
    renaming?.let { e ->
        RenameDialog(e, onDismiss = { renaming = null })
    }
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

@Composable
private fun AddExitDialog(initial: String?, onDismiss: () -> Unit) {
    val ctx = LocalContext.current
    var text by remember {
        mutableStateOf(initial ?: clipboardText(ctx)?.takeIf { it.contains("mqvpn://") }?.let(::cleanLink) ?: "")
    }
    var name by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add a server") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = text,
                    onValueChange = {
                        text = it
                        error = null
                    },
                    label = { Text("Server link (mqvpn://…)") },
                    minLines = 2,
                    maxLines = 4,
                    modifier = Modifier.fillMaxWidth(),
                )
                TextButton(onClick = { clipboardText(ctx)?.let { text = cleanLink(it) } }) { Text("Paste") }
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it.take(24) },
                    label = { Text("Name, e.g. Miami") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                error?.let { Text(it, color = Bad, style = MaterialTheme.typography.bodySmall) }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                val (exit, problem) = exitFromLink(text, name)
                if (exit == null) {
                    error = problem
                } else {
                    ConfigStore.update { c ->
                        val others = c.exits.filterNot { it.host == exit.host && it.port == exit.port }
                        c.copy(exits = others + exit, activeExit = exit.id)
                    }
                    Tunnel.reconnect("Switching to ${exit.name}…")
                    onDismiss()
                }
            }) { Text("Add") }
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
