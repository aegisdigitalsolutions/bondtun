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

/** Under the switch in More → Switches. Does nothing until Start is tapped. */
@Composable
fun AwareTestRow() {
    var open by remember { mutableStateOf(false) }
    ActionRow("Open the Wi-Fi Aware test", value = "Open", onClick = { open = true })
    if (open) AwareTestDialog { open = false }
}

@Composable
private fun AwareTestDialog(close: () -> Unit) {
    val ctx = LocalContext.current
    val state by AwareTest.state.collectAsState()
    // asked again on every change: it goes off with Wi-Fi, and maybe with the hotspot
    val ability = remember(state) { AwareTest.ability(ctx) }
    var code by remember { mutableStateOf("") }
    var side by remember { mutableStateOf(AwareTest.Side.FIND) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        if (ok) AwareTest.start(ctx, side)
    }
    fun begin(which: AwareTest.Side) {
        side = which
        if (ctx.checkSelfPermission(AwareTest.PERMISSION) == PackageManager.PERMISSION_GRANTED) AwareTest.start(ctx, which)
        else ask.launch(AwareTest.PERMISSION)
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
                    "On the iPhone, open More → Switches → Wi-Fi Aware test and make sure the test is stopped. " +
                        "To pair, tap Show on one phone and Find on the other, then type the code. " +
                        "To link once paired: set the iPhone to Answers, start its test, then Find here and tap it.",
                    style = MaterialTheme.typography.bodySmall,
                )
                if (!state.running && ability.pairing) {
                    TextButton(onClick = { begin(AwareTest.Side.SHOW) }) { Text("Show this phone") }
                    TextButton(onClick = { begin(AwareTest.Side.FIND) }) { Text("Find the other device") }
                }
                state.shownCode?.let {
                    Text("Type this on the other device: $it", style = MaterialTheme.typography.titleMedium)
                }
                state.found.forEach { d ->
                    TextButton(onClick = { AwareTest.pick(d.id) }) {
                        Text(
                            d.name + when {
                                d.paired -> ": tap to link"
                                d.pairable -> ": tap to pair"
                                else -> ": not open to pairing now, tap to try"
                            },
                        )
                    }
                }
                if (state.wantsCode) {
                    OutlinedTextField(code, { code = it }, label = { Text("Code on the other device") }, singleLine = true)
                    TextButton(onClick = { AwareTest.code(code); code = "" }) { Text("Pair") }
                }
                Text(text, style = MaterialTheme.typography.bodySmall)
            }
        },
        confirmButton = {
            if (state.running) {
                TextButton(onClick = { AwareTest.stop() }) { Text("Stop") }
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
