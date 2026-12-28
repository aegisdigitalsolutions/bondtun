@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.app.KeyguardManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.ServerButton
import com.faxe.bondtun.ServerControl
import com.faxe.bondtun.ServerRecord
import serverctl.Client

/** More → Switches → Open Server. */
class ServerActivity : ComponentActivity() {
    private var asking = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            BondtunTheme {
                Surface(color = Ground, modifier = Modifier.fillMaxSize()) {
                    Box(Modifier.safeDrawingPadding()) { ServerScreens(unlock = ::unlock, close = ::finish) }
                }
            }
        }
        if (savedInstanceState == null && !ServerControl.state.value.unlocked) unlock()
    }

    override fun onStart() {
        super.onStart()
        ServerControl.back()
    }

    override fun onStop() {
        ServerControl.away()
        super.onStop()
    }

    private fun unlock() {
        if (asking) return
        if (getSystemService(KeyguardManager::class.java)?.isDeviceSecure != true) {
            ServerControl.say("Set a screen lock on this phone first: it protects the key to your server.")
            return
        }
        val prompt = BiometricPrompt.Builder(this)
            .setTitle("Unlock control of your server")
        if (Build.VERSION.SDK_INT >= 30) {
            prompt.setAllowedAuthenticators(
                BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL,
            )
        } else {
            @Suppress("DEPRECATION")
            prompt.setDeviceCredentialAllowed(true)
        }
        asking = true
        prompt.build().authenticate(
            CancellationSignal(), mainExecutor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult?) {
                    asking = false
                    ServerControl.unlocked()
                }

                override fun onAuthenticationError(code: Int, text: CharSequence?) {
                    asking = false
                    val cancelled = code == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED ||
                        code == BiometricPrompt.BIOMETRIC_ERROR_CANCELED
                    ServerControl.say(if (cancelled) null else text?.toString())
                }
            },
        )
    }
}

/** What is open on top of the Server screen: the terminal ([button] null) or a button's output. */
private class Output(val client: Client, val button: ServerButton?)

@Composable
private fun ServerScreens(unlock: () -> Unit, close: () -> Unit) {
    val s by ServerControl.state.collectAsState()
    var output by remember { mutableStateOf<Output?>(null) }
    LaunchedEffect(s.unlocked) { if (!s.unlocked) output = null }

    val open = output
    if (open != null) {
        val leave = {
            output = null
            if (open.button != null) ServerControl.refresh()
        }
        BackHandler(onBack = leave)
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = leave) { Text("Close") }
                Text(open.button?.title ?: s.current?.name ?: "Terminal", style = MaterialTheme.typography.titleMedium, color = Ink)
            }
            AndroidView(
                factory = { ServerTerminal(it, open.client, open.button?.id) },
                modifier = Modifier.fillMaxWidth().weight(1f),
                onRelease = {
                    it.stop()
                    it.destroy()
                },
            )
        }
        return
    }
    ServerScreen(s, unlock, close) { output = it }
}

@Composable
private fun ServerScreen(s: ServerControl.State, unlock: () -> Unit, close: () -> Unit, open: (Output) -> Unit) {
    val ctx = LocalContext.current
    val config by ConfigStore.config.collectAsState()
    var editing by remember { mutableStateOf<ServerRecord?>(null) }
    var confirm by remember { mutableStateOf<ServerButton?>(null) }
    var confirmRemove by remember { mutableStateOf(false) }
    var password by remember(s.selected) { mutableStateOf("") }

    Screen("Server", "Your server, reached on this phone's own lines. It works when Bondtun doesn't.") {
        if (!s.unlocked) {
            Panel(footer = "This controls your whole server, so it opens with your fingerprint or screen lock, and locks itself two minutes after you leave.") {
                ActionRow("Unlock", titleColor = Accent, onClick = unlock)
                RowDivider()
                ActionRow("Close", onClick = close)
            }
            s.problem?.let { Banner(it, color = Bad) }
            return@Screen
        }

        val client = s.client
        Panel("Server", footer = client?.let { ServerControl.route(it) }) {
            s.servers.forEach { r ->
                ChoiceRow(r.name, "${r.user}@${r.host}", selected = r.id == s.current?.id) {
                    if (r.id != s.current?.id) ServerControl.select(r.id)
                }
                RowDivider()
            }
            s.current?.let { r ->
                ActionRow("Change ${r.name}", onClick = { editing = r })
                RowDivider()
            }
            // your own servers from Location that aren't here yet (countries run on the same one)
            config.exits.filter { e -> !e.relayed && s.servers.none { it.host == e.host } }.distinctBy { it.host }.forEach { e ->
                ActionRow("Add ${e.name}", titleColor = Accent, onClick = { ServerControl.add(ServerRecord(name = e.name, host = e.host)) })
                RowDivider()
            }
            ActionRow("Add another server", titleColor = Accent, onClick = { editing = ServerRecord(name = "", host = "") })
            if (s.busy != null) {
                RowDivider()
                ActionRow(s.busy + "…")
            } else if (client == null && s.current?.ready == true) {
                RowDivider()
                ActionRow("Connect", titleColor = Accent, onClick = { ServerControl.connect() })
            }
        }
        s.problem?.let { Banner(it, color = Bad) }
        if (s.changed) {
            Panel { ActionRow("I replaced this server: forget its old key", titleColor = Bad, onClick = { ServerControl.forgetHostKey() }) }
        }

        val r = s.current
        if (client == null) {
            if (r != null && !r.ready) {
                Panel(
                    "Set up, once",
                    footer = "This phone made its own key. Put it on the server one of two ways: with the server's password, which is " +
                        "used once and not kept, or by running the copied command on the server. After that, no password.",
                ) {
                    OutlinedTextField(
                        password, { password = it },
                        label = { Text("Password for ${r.user}") },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                    )
                    ActionRow("Sign in once and add this phone", titleColor = if (password.isEmpty()) Dim else Accent, onClick = {
                        if (password.isNotEmpty()) {
                            ServerControl.connect(password)
                            password = ""
                        }
                    })
                    RowDivider()
                    ActionRow("Or copy a command for Termius", value = "Copy", onClick = {
                        copyText(ctx, "Bondtun server", ServerControl.installCommand)
                    })
                    RowDivider()
                    ActionRow("I ran the command: connect", onClick = { ServerControl.connect() })
                }
            }
        } else {
            if (s.buttonsOn) {
                Panel("Status") {
                    s.rows.forEach { row ->
                        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp)) {
                            Text(row.title, Modifier.weight(1f), color = Ink)
                            Text(row.value, color = stateColor(row.state))
                        }
                        RowDivider()
                    }
                    ActionRow("Refresh", titleColor = Accent, onClick = { ServerControl.refresh() })
                }
                Panel("Buttons") {
                    ServerControl.buttons.forEachIndexed { i, b ->
                        if (i > 0) RowDivider()
                        ActionRow(b.title, b.detail, onClick = { if (b.confirm.isEmpty()) open(Output(client, b)) else confirm = b })
                    }
                }
            }
            if (s.terminalOn) {
                Panel(footer = "Anything you can type in Termius. It closes when you leave it, and what was running in it stops.") {
                    ActionRow("Open the terminal", titleColor = Accent, onClick = { open(Output(client, null)) })
                }
            }
            Panel { ActionRow("Remove this phone's access", titleColor = Bad, onClick = { confirmRemove = true }) }
        }
        Panel {
            ActionRow("Lock", onClick = { ServerControl.lock() })
            RowDivider()
            ActionRow("Close", onClick = close)
        }
    }

    editing?.let { r -> ServerEditor(r, isNew = s.servers.none { it.id == r.id }) { editing = null } }

    s.newcomer?.let { n ->
        AlertDialog(
            onDismissRequest = { ServerControl.reject() },
            title = { Text("Is this your server?") },
            text = {
                Text(
                    "First time here. Its key is\n${n.fingerprint}\n\nTo be sure, run this on the server in Termius or its web " +
                        "console, and compare:\nfor f in /etc/ssh/ssh_host_*.pub; do ssh-keygen -lf \$f; done\n\n" +
                        "From then on, a different server is refused.",
                )
            },
            confirmButton = { TextButton(onClick = { ServerControl.approve(n) }) { Text("Trust and connect") } },
            dismissButton = { TextButton(onClick = { ServerControl.reject() }) { Text("Cancel") } },
        )
    }

    confirm?.let { b ->
        Ask(b.title, b.confirm, b.title, { confirm = null }) { s.client?.let { open(Output(it, b)) } }
    }
    if (confirmRemove) {
        Ask(
            "Remove this phone's access?", "Takes this phone's key off the server. Your other devices keep theirs.",
            "Remove", { confirmRemove = false },
        ) { ServerControl.removeAccess() }
    }
}

private fun stateColor(state: String): Color = when (state) {
    "good" -> Accent
    "warn" -> Warn
    "bad" -> Bad
    else -> Dim
}

@Composable
private fun Ask(title: String, text: String, yes: String, close: () -> Unit, act: () -> Unit) {
    AlertDialog(
        onDismissRequest = close,
        title = { Text(title) },
        text = { Text(text) },
        confirmButton = {
            TextButton(onClick = {
                close()
                act()
            }) { Text(yes, color = Bad) }
        },
        dismissButton = { TextButton(onClick = close) { Text("Cancel") } },
    )
}

@Composable
private fun ServerEditor(record: ServerRecord, isNew: Boolean, close: () -> Unit) {
    var name by remember { mutableStateOf(record.name) }
    var host by remember { mutableStateOf(record.host) }
    var port by remember { mutableStateOf(record.port.toString()) }
    var user by remember { mutableStateOf(record.user) }
    val number = port.toIntOrNull()?.takeIf { it in 1..65535 }
    val ok = host.isNotBlank() && user.isNotBlank() && number != null
    AlertDialog(
        onDismissRequest = close,
        title = { Text(if (isNew) "Add a server" else record.name) },
        text = {
            Column {
                OutlinedTextField(name, { name = it }, label = { Text("Name") }, singleLine = true)
                OutlinedTextField(
                    host, { host = it }, label = { Text("Address") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                )
                OutlinedTextField(
                    port, { port = it }, label = { Text("Port (22 unless you changed it)") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                )
                OutlinedTextField(user, { user = it }, label = { Text("Account (the buttons need root)") }, singleLine = true)
                if (!isNew) {
                    TextButton(onClick = {
                        ServerControl.forget(record.id)
                        close()
                    }) { Text("Forget this server on this phone", color = Bad) }
                }
            }
        },
        confirmButton = {
            TextButton(enabled = ok, onClick = {
                val r = record.copy(
                    name = name.trim().ifEmpty { host.trim() }, host = host.trim(), port = number ?: 22, user = user.trim(),
                )
                if (isNew) ServerControl.add(r) else ServerControl.update(r)
                close()
            }) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = close) { Text("Cancel") } },
    )
}
