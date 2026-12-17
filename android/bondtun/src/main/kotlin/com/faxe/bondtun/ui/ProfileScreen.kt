@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.content.Context
import android.content.Intent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import kotlinx.coroutines.delay
import com.mqvpn.sdk.core.model.MqvpnState
import com.faxe.bondtun.Tunnel
import com.faxe.bondtun.TestMode
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.graphics.drawable.toBitmap
import com.faxe.bondtun.ProfileStore
import com.faxe.bondtun.ServerLink
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.deviceName
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.Kind
import com.faxe.bondtun.profile.ProfileCodec
import com.faxe.bondtun.profile.ProfileKey
import com.faxe.bondtun.profile.ProfileKeys
import com.faxe.bondtun.profile.ProfileValues
import com.faxe.bondtun.shareWifi
import com.faxe.bondtun.skipApps
import com.faxe.bondtun.teamKey
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.security.SecureRandom
import java.util.Locale

/** 20 letters and digits, easy to read out and type on the iPhones. */
private fun newTeamKey(): String {
    val alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
    val rnd = SecureRandom()
    return (1..20).map { alphabet[rnd.nextInt(alphabet.length)] }.joinToString("")
}

/** The same DNS choices as the iPhone's dns-server presets. */
private val DNS_PRESETS = listOf(
    "Fastest: Cloudflare + Google" to "1.1.1.1, 8.8.8.8, 1.0.0.1, 8.8.4.4",
    "Fastest, with extra backups (+ Quad9)" to "1.1.1.1, 8.8.8.8, 9.9.9.9, 1.0.0.1, 8.8.4.4, 149.112.112.112",
    "Block ads and trackers: AdGuard" to "94.140.14.14, 94.140.15.15",
    "Block malware: Cloudflare + Quad9" to "1.1.1.2, 9.9.9.9, 1.0.0.2, 149.112.112.112",
    "Control D (no filtering)" to "76.76.2.0, 76.76.10.0",
)

private val PROFILE_HEADER = Regex("""(?im)^\s*\[(general|engine|lines)]\s*$""")

private fun looksLikeProfile(text: String): Boolean = PROFILE_HEADER.containsMatchIn(text)

@Composable
fun ProfileScreen() {
    val state by ProfileStore.profile.collectAsState()
    val share by ShareService.state.collectAsState()
    val ctx = LocalContext.current
    val v = state.values
    var picking by remember { mutableStateOf(false) }
    var editingText by remember { mutableStateOf(false) }
    var pasting by remember { mutableStateOf(false) }
    var resetting by remember { mutableStateOf(false) }
    var copied by remember { mutableStateOf(false) }
    var showAdvanced by rememberSaveable { mutableStateOf(false) }
    var key by remember(v.teamKey) { mutableStateOf(v.teamKey) }
    var name by remember(v.deviceName) { mutableStateOf(v.deviceName) }

    if (picking) {
        AppPicker(
            initial = v.skipApps.toSet(),
            onDone = { chosen ->
                ProfileStore.set(K.skipApps, chosen.sorted().joinToString(", "))
                picking = false
            },
            onCancel = { picking = false },
        )
        return
    }
    if (editingText) {
        ProfileTextEditor(
            initial = state.text,
            onSave = {
                ProfileStore.save(it)
                editingText = false
            },
            onCancel = { editingText = false },
        )
        return
    }

    Screen("Profile", "Every setting, in the same format as the iPhone's profile. Changes apply on their own while connected.") {
        if (state.errors > 0) {
            Banner(
                "${state.errors} ${if (state.errors == 1) "line has a problem" else "lines have problems"}; " +
                    "those settings use their defaults.",
                action = "Show",
                color = Bad,
            ) { editingText = true }
        }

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
                    TextButton(onClick = { ProfileStore.set(K.teamKey, key) }, enabled = key != v.teamKey) {
                        Text("Save")
                    }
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
                    onClick = { ProfileStore.set(K.deviceName, name.trim().ifEmpty { null }) },
                    enabled = name != v.deviceName,
                ) { Text("Save") }
            }
        }

        TestPanel(v)

        Panel("Lines", footer = "Wi-Fi and cellular on = bonded. share lends this phone's lines to your iPhones and iPad.") {
            val lineKeys = ProfileKeys.onThisPhone("Lines").filter { it.id != K.teamKey && it.id != K.deviceName }
            lineKeys.forEachIndexed { i, k ->
                if (i > 0) RowDivider()
                KeyRow(k, v, guard = { value -> lineGuard(k.id, value, v) })
            }
        }

        Panel(
            "Apps that skip the VPN",
            footer = "Banking, payment and carrier apps that refuse VPNs use this phone's normal connection.",
        ) {
            ActionRow(
                if (v.skipApps.isEmpty()) "None" else "${v.skipApps.size} apps",
                "Tap to choose",
                value = "Choose",
                onClick = { picking = true },
            )
        }

        SettingsPanel("General", v, showAdvanced, skip = setOf(K.skipApps)) {
            RowDivider()
            ActionRow(
                "Kill switch",
                "Android does this itself: More → Always-on and kill switch.",
            )
        }
        SettingsPanel("Engine", v, showAdvanced)
        CcPanel("BBR2", v)
        CcPanel("BBR", v)

        Panel {
            ToggleRow(
                "Show advanced settings",
                "TCP lane limits, reinjection, BBRv2, tun-mtu, queues and more.",
                checked = showAdvanced,
            ) { showAdvanced = it }
        }

        Panel(
            "The profile",
            footer = "Paste brings another device's General and Engine settings and its rules. This phone keeps its " +
                "own lines, sharing, name and skip list; server links in it are added to Location.",
        ) {
            ActionRow("Edit as text", "Every setting with its note", onClick = { editingText = true })
            RowDivider()
            ActionRow("Paste a profile", "From the iPhone: Profile → Edit as text, select all, copy", onClick = { pasting = true })
            RowDivider()
            ActionRow(
                if (copied) "Copied" else "Copy this profile",
                "To paste into the iPhone, or to keep",
                titleColor = if (copied) Accent else Ink,
                onClick = {
                    copyText(ctx, "Bondtun profile", state.text)
                    copied = true
                },
            )
            RowDivider()
            ActionRow("Back to this phone's defaults", "Keeps the team key, name, lines and skip list", onClick = { resetting = true })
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
                        if (share.haveWifi && v.shareWifi) add("Wi-Fi")
                    }.joinToString(" and ").ifEmpty { "none: check mobile data" },
                )
            }
        }
    }

    if (pasting) PasteDialog(onDismiss = { pasting = false })
    if (resetting) {
        AlertDialog(
            onDismissRequest = { resetting = false },
            title = { Text("Back to defaults?") },
            text = {
                Text(
                    "Every setting goes back to what this phone ran before profiles. " +
                        "Your team key, name, lines and skip list stay.",
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    ProfileStore.resetToDefaults()
                    resetting = false
                }) { Text("Reset", color = Bad) }
            },
            dismissButton = { TextButton(onClick = { resetting = false }) { Text("Cancel") } },
        )
    }
}

/** At least one of this phone's own lines stays on. */
private fun lineGuard(id: String, value: String?, v: ProfileValues): String? {
    if (id != K.wifi && id != K.cellular) return null
    val other = if (id == K.wifi) K.cellular else K.wifi
    // lane carries no traffic of this phone's own, so it counts as off here
    val noLine = setOf("off", "lane")
    val turningOff = (value ?: ProfileKeys.byId[id]?.defaultValue) in noLine
    return if (turningOff && v.string(other).lowercase() in noLine) "At least one line has to stay on." else null
}

/** One section's settings: the everyday ones, plus the advanced ones when asked. */
@Composable
private fun SettingsPanel(
    section: String,
    v: ProfileValues,
    showAdvanced: Boolean,
    skip: Set<String> = emptySet(),
    extra: @Composable () -> Unit = {},
) {
    val keys = ProfileKeys.onThisPhone(section).filter { it.id !in skip && (showAdvanced || !it.advanced) }
    val hidden = ProfileKeys.onThisPhone(section).count { it.advanced && it.id !in skip }
    Panel(section, footer = if (!showAdvanced && hidden > 0) "$hidden more under Show advanced settings." else null) {
        keys.forEachIndexed { i, k ->
            if (i > 0) RowDivider()
            KeyRow(k, v)
        }
        extra()
    }
}

/** Test mode: try the limits and the BBR numbers on the running tunnel, live and unsaved. */
@Composable
private fun TestPanel(v: ProfileValues) {
    val tried by TestMode.values.collectAsState()
    val state by Tunnel.state.collectAsState()
    var open by remember { mutableStateOf(false) }
    var stats by remember { mutableStateOf<Pair<Double, Double>?>(null) }
    LaunchedEffect(open) {
        while (open) {
            stats = TestMode.uploadStats()
            delay(1000)
        }
    }
    val connected = state is MqvpnState.Connected
    val cc = if (v.string(K.congestion).lowercase() == "bbr") "BBR" else "BBR2"
    Panel(
        "Test mode",
        footer = "A value you try takes effect on the next packet, without reconnecting, and isn't saved. " +
            "Keep puts what you tried in your profile; Undo, or a reconnect, goes back to it.",
    ) {
        ActionRow(
            if (tried.isEmpty()) "Try settings live" else "${tried.size} settings live, not saved",
            if (connected) "The limits, and the $cc numbers (congestion is ${v.string(K.congestion)})" else "Connect first",
            value = if (open) "Hide" else "Open",
            onClick = { open = !open },
        )
        if (open) {
            stats?.let { (budget, got) ->
                RowDivider()
                Text(
                    String.format(Locale.US, "Upload budget %.1f Mbps · got through %.1f", budget, got),
                    style = MaterialTheme.typography.bodySmall,
                    color = Dim,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                )
            }
            val keys = listOf(K.uploadLimit, K.followPercent, K.followWindow, K.followStart, K.uploadBurst)
                .mapNotNull { ProfileKeys.byId[it] } + ProfileKeys.keys(cc)
            keys.forEach { k ->
                RowDivider()
                TestRow(k, v, tried[k.id], connected)
            }
            if (tried.isNotEmpty()) {
                RowDivider()
                Row(Modifier.padding(horizontal = 8.dp)) {
                    TextButton(onClick = { TestMode.keep() }) { Text("Keep in my profile") }
                    Spacer(Modifier.weight(1f))
                    TextButton(onClick = { TestMode.undo() }) { Text("Undo", color = Bad) }
                }
            }
        }
    }
}

/** One setting in test mode: what is in effect, and a value to try. */
@Composable
private fun TestRow(key: ProfileKey, v: ProfileValues, tried: String?, connected: Boolean) {
    val profileValue = v.values[key.id] ?: key.defaultValue ?: key.protocolValue ?: ""
    var draft by remember(key.id) { mutableStateOf("") }
    var error by remember(key.id) { mutableStateOf<String?>(null) }
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(key.name, fontFamily = FontFamily.Monospace, color = Ink, modifier = Modifier.weight(1f))
            if (tried != null) {
                Pill("testing", Warn)
                Spacer(Modifier.width(8.dp))
            }
            Text((tried ?: profileValue).ifEmpty { "–" }, fontFamily = FontFamily.Monospace, color = Dim)
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(
                value = draft,
                onValueChange = { draft = it },
                singleLine = true,
                placeholder = { Text(profileValue, color = Dim) },
                textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 15.sp),
                keyboardOptions = KeyboardOptions(
                    keyboardType = KeyboardType.Text,
                    capitalization = KeyboardCapitalization.None,
                    autoCorrectEnabled = false,
                ),
                modifier = Modifier.weight(1f),
            )
            TextButton(
                onClick = {
                    val t = draft.trim()
                    val p = key.problem(t)
                    when {
                        p != null -> error = p
                        TestMode.tryLive(key.id, t) -> {
                            draft = ""
                            error = null
                        }
                        else -> error = "Connect first."
                    }
                },
                enabled = connected && draft.isNotBlank(),
            ) { Text("Try") }
            if (tried != null) {
                TextButton(onClick = { TestMode.tryLive(key.id, null) }) { Text("Reset") }
            }
        }
        val unusual = tried?.let { key.unusual(it) }
        when {
            error != null -> Text(error!!, style = MaterialTheme.typography.bodySmall, color = Bad)
            unusual != null -> Text(unusual, style = MaterialTheme.typography.bodySmall, color = Warn)
        }
    }
}

/** [BBR2] / [BBR]: every number the engine takes, folded until opened. */
@Composable
private fun CcPanel(section: String, v: ProfileValues) {
    var open by remember(section) { mutableStateOf(false) }
    val keys = ProfileKeys.keys(section)
    val set = keys.count { v.isSet(it.id) }
    Panel(
        section,
        footer = "How this phone sends (uploads) while congestion is ${section.lowercase()}. Nothing is preset: " +
            "a number you leave empty keeps the protocol's own, shown in grey.",
    ) {
        ActionRow(
            "${keys.size} numbers",
            if (set == 0) "All at the protocol's own" else "$set set by you",
            value = if (open) "Hide" else "Show",
            onClick = { open = !open },
        )
        if (open) {
            keys.forEach { k ->
                RowDivider()
                KeyRow(k, v)
            }
        }
    }
}

/** One setting: its name as written in the file, its control, its note. */
@Composable
private fun KeyRow(key: ProfileKey, v: ProfileValues, guard: (String?) -> String? = { null }) {
    val id = key.id
    val set = v.isSet(id)
    val written = v.values[id]
    val shown = written ?: key.defaultValue ?: ""
    var error by remember(id) { mutableStateOf<String?>(null) }
    var choosing by remember(id) { mutableStateOf(false) }
    var presets by remember(id) { mutableStateOf(false) }
    var draft by remember(id, shown) { mutableStateOf(shown) }

    fun commit(value: String?) {
        guard(value)?.let {
            error = it
            return
        }
        error = null
        ProfileStore.set(id, value)
    }

    val kind = key.kind
    val choices: List<String>? = when {
        kind is Kind.Choice -> kind.options
        kind == Kind.Bool && key.defaultValue == null -> listOf("true", "false")
        else -> null
    }
    val default = key.defaultValue
    val differs = set && (default == null || written?.trim()?.lowercase() != default.lowercase())

    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                key.name,
                fontFamily = FontFamily.Monospace,
                style = MaterialTheme.typography.bodyLarge,
                color = Ink,
                modifier = Modifier.weight(1f),
            )
            if (!set) {
                Pill(if (key.protocolValue != null) "protocol" else "default", Dim)
                Spacer(Modifier.width(8.dp))
            }
            when {
                kind == Kind.Bool && choices == null ->
                    Switch(checked = v.bool(id), onCheckedChange = { commit(if (it) "true" else "false") })
                choices != null ->
                    TextButton(onClick = { choosing = true }) {
                        Text(
                            if (written == null && key.defaultValue == null) {
                                key.protocolValue?.let { "protocol ($it)" } ?: "engine default"
                            } else {
                                shown.ifEmpty { "–" }
                            },
                        )
                    }
            }
        }
        if (choices == null && kind != Kind.Bool) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    singleLine = true,
                    placeholder = { Text(placeholder(key), color = Dim) },
                    textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 15.sp),
                    keyboardOptions = KeyboardOptions(
                        keyboardType = when (kind) {
                            // a minus sign needs the full keyboard (thread-priority)
                            is Kind.Num -> if (kind.range.first < 0) KeyboardType.Text else KeyboardType.Number
                            is Kind.Dec -> KeyboardType.Decimal
                            else -> KeyboardType.Text
                        },
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                    ),
                    modifier = Modifier.weight(1f),
                )
                TextButton(
                    onClick = {
                        val t = draft.trim()
                        if (t.isEmpty() && (kind is Kind.Num || kind is Kind.Dec || kind is Kind.Decs)) {
                            commit(null) // an empty number goes back to the default (or the protocol's)
                        } else {
                            val p = key.problem(t)
                            if (p != null) error = p else commit(t)
                        }
                    },
                    enabled = draft.trim() != shown.trim(),
                ) { Text("Save") }
            }
            if (id == K.dnsServer) {
                Box {
                    TextButton(onClick = { presets = true }) { Text("Use a preset") }
                    DropdownMenu(expanded = presets, onDismissRequest = { presets = false }) {
                        DNS_PRESETS.forEach { (title, servers) ->
                            DropdownMenuItem(text = { Text(title) }, onClick = {
                                presets = false
                                commit(servers)
                            })
                        }
                    }
                }
            }
        }
        Text(key.note, style = MaterialTheme.typography.bodySmall, color = Dim)
        if (differs) {
            TextButton(onClick = { commit(null) }) {
                Text(
                    key.protocolValue?.let { "Use the protocol's ($it)" }
                        ?: ("Use the default" + (key.defaultValue?.let { if (it.isEmpty()) "" else " ($it)" } ?: "")),
                )
            }
        }
        // set to a number outside the usual range: said, never refused
        val unusual = written?.let { key.unusual(it) }
        when {
            error != null -> Text(error!!, style = MaterialTheme.typography.bodySmall, color = Bad)
            unusual != null -> Text(unusual, style = MaterialTheme.typography.bodySmall, color = Warn)
        }
        // [BBR2] / [BBR]: whether this phone and the server use it (engine-patches.sh 13)
        if ((key.section == "BBR2" || key.section == "BBR") && written != null) {
            val ask = v.bool(com.faxe.bondtun.profile.K.serverScheduler)
            com.faxe.bondtun.profile.CcStatus.line(id, com.faxe.bondtun.profile.CcStatus.live, ask)?.let { (text, tone) ->
                Text(
                    text, style = MaterialTheme.typography.bodySmall,
                    color = when (tone) {
                        com.faxe.bondtun.profile.CcStatus.Tone.OK -> Accent
                        com.faxe.bondtun.profile.CcStatus.Tone.WARN -> Warn
                        com.faxe.bondtun.profile.CcStatus.Tone.BAD -> Bad
                    },
                )
            }
        }
    }

    if (choosing && choices != null) {
        AlertDialog(
            onDismissRequest = { choosing = false },
            title = { Text(key.name, fontFamily = FontFamily.Monospace) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text(key.note, style = MaterialTheme.typography.bodySmall, color = Dim)
                    if (key.defaultValue == null) {
                        ChoiceRow(key.protocolValue?.let { "protocol's ($it)" } ?: "engine default", selected = written == null) {
                            choosing = false
                            commit(null)
                        }
                    }
                    choices.forEach { option ->
                        ChoiceRow(
                            option + if (option == key.defaultValue) "  (default)" else "",
                            selected = shown.lowercase() == option && (written != null || key.defaultValue != null),
                        ) {
                            choosing = false
                            commit(option)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { choosing = false }) { Text("Close") } },
        )
    }
}

private fun placeholder(key: ProfileKey): String = key.protocolValue ?: when (val k = key.kind) {
    is Kind.Num -> (if (k.zero) "usually 0 or " else "usually ") + "${k.range.first}-${k.range.last}"
    Kind.Ips -> "1.1.1.1, 8.8.8.8"
    Kind.Ports -> "443"
    Kind.Names -> if (key.id == K.skipApps) "com.example.bank" else "Home, Office"
    Kind.CopyPorts -> "off, all-udp or 5060, 3478"
    Kind.Host -> "www.google.com"
    else -> key.defaultValue ?: ""
}

// MARK: the whole file as text

@Composable
private fun ProfileTextEditor(initial: String, onSave: (String) -> Unit, onCancel: () -> Unit) {
    var text by remember { mutableStateOf(initial) }
    val diags = remember(text) { ProfileCodec.parse(text).diagnostics }
    val errors = diags.count { it.isError }
    BackHandler(onBack = onCancel)
    Column(Modifier.fillMaxSize().padding(horizontal = 16.dp, vertical = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("Edit as text", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, color = Ink)
                Text(
                    when {
                        diags.isEmpty() -> "No problems"
                        errors == 0 -> "${diags.size} notes"
                        else -> "$errors ${if (errors == 1) "problem" else "problems"}: those lines use their defaults"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = if (errors > 0) Bad else Dim,
                )
            }
            TextButton(onClick = onCancel) { Text("Cancel") }
            TextButton(onClick = { onSave(text) }, enabled = text != initial) { Text("Save") }
        }
        if (diags.isNotEmpty()) {
            Column(Modifier.fillMaxWidth().heightIn(max = 140.dp).verticalScroll(rememberScrollState())) {
                diags.forEach { d ->
                    Text(
                        (if (d.line > 0) "Line ${d.line}: " else "") + d.message,
                        style = MaterialTheme.typography.bodySmall,
                        color = if (d.isError) Bad else Warn,
                    )
                }
            }
        }
        OutlinedTextField(
            value = text,
            onValueChange = { text = it },
            textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 13.sp),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
            modifier = Modifier.fillMaxWidth().weight(1f).padding(top = 8.dp),
        )
    }
}

@Composable
private fun PasteDialog(onDismiss: () -> Unit) {
    val ctx = LocalContext.current
    var text by remember { mutableStateOf(clipboardText(ctx)?.takeIf { looksLikeProfile(it) } ?: "") }
    var error by remember { mutableStateOf<String?>(null) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Paste a profile") },
        text = {
            Column {
                Text(
                    "On the iPhone: Profile → Edit as text, select all, copy. This phone takes its General and " +
                        "Engine settings and its rules, and keeps its own lines, sharing, name and skip list.",
                    style = MaterialTheme.typography.bodySmall,
                    color = Dim,
                )
                OutlinedTextField(
                    value = text,
                    onValueChange = {
                        text = it
                        error = null
                    },
                    label = { Text("Profile text") },
                    textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 12.sp),
                    modifier = Modifier.fillMaxWidth().heightIn(min = 120.dp, max = 260.dp).padding(top = 8.dp),
                )
                TextButton(onClick = { clipboardText(ctx)?.let { text = it } }) { Text("Paste") }
                error?.let { Text(it, color = Bad, style = MaterialTheme.typography.bodySmall) }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                if (!looksLikeProfile(text)) {
                    error = "That isn't a profile: it needs a [General], [Engine] or [Lines] section."
                } else {
                    val links = ProfileStore.paste(text)
                    addLocations(links.mapNotNull { (n, link) -> ServerLink.parse(link)?.copy(name = n) })
                    onDismiss()
                }
            }) { Text("Use it") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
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
    BackHandler(onBack = onCancel)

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
