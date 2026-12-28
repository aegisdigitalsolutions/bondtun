package com.faxe.bondtun.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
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
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.AwareTest

/** More → Wi-Fi Aware test. Does nothing until Start is tapped. */
@Composable
fun AwareTestPanel() {
    var open by remember { mutableStateOf(false) }
    Panel(
        "Wi-Fi Aware test",
        footer = "Can this phone link to an iPhone without a hotspot? Does nothing until you start it.",
    ) {
        ActionRow("Open the test", value = "Open", onClick = { open = true })
    }
    if (open) AwareTestDialog { open = false }
}

@Composable
private fun AwareTestDialog(close: () -> Unit) {
    val ctx = LocalContext.current
    val state by AwareTest.state.collectAsState()
    // asked again on every change: it goes off with Wi-Fi, and maybe with the hotspot
    val ability = remember(state) { AwareTest.ability(ctx) }
    var code by remember { mutableStateOf("") }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        if (ok) AwareTest.start(ctx)
    }
    val text = (listOf(ability.verdict) + ability.lines + listOfNotNull(state.link) + state.log).joinToString("\n")

    AlertDialog(
        onDismissRequest = close,
        title = { Text("Wi-Fi Aware test") },
        text = {
            Column(
                Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "On the iPhone: More → Wi-Fi Aware test → Show this device. Then tap Start here.",
                    style = MaterialTheme.typography.bodySmall,
                )
                if (state.wantsCode) {
                    OutlinedTextField(code, { code = it }, label = { Text("Code on the iPhone") }, singleLine = true)
                    TextButton(onClick = { AwareTest.code(code); code = "" }) { Text("Pair") }
                }
                Text(text, style = MaterialTheme.typography.bodySmall)
            }
        },
        confirmButton = {
            if (state.running) {
                TextButton(onClick = { AwareTest.stop() }) { Text("Stop") }
            } else if (ability.pairing) {
                TextButton(onClick = {
                    if (ctx.checkSelfPermission(AwareTest.PERMISSION) == PackageManager.PERMISSION_GRANTED) AwareTest.start(ctx)
                    else ask.launch(AwareTest.PERMISSION)
                }) { Text("Start") }
            }
        },
        dismissButton = {
            TextButton(onClick = {
                ctx.getSystemService(ClipboardManager::class.java)
                    ?.setPrimaryClip(ClipData.newPlainText("Bondtun Wi-Fi Aware test", text))
            }) { Text("Copy") }
            TextButton(onClick = close) { Text("Close") }
        },
    )
}
