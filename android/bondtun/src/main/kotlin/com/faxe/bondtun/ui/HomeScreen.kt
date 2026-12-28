@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.SignalCellularAlt
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.EventLog
import com.faxe.bondtun.LaneLive
import com.faxe.bondtun.NetDevice
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.SuperNetwork
import com.faxe.bondtun.ProfileStore
import com.faxe.bondtun.Tunnel
import com.faxe.bondtun.TestMode
import com.faxe.bondtun.borrowCellular
import com.faxe.bondtun.borrowTeamKey
import com.faxe.bondtun.canShare
import com.faxe.bondtun.deviceName
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.shareWifi
import com.faxe.bondtun.teamKey
import com.mqvpn.sdk.core.model.MqvpnState
import java.util.Locale

@Composable
fun HomeScreen(openProfile: () -> Unit, openLocation: () -> Unit) {
    val config by ConfigStore.config.collectAsState()
    val profileState by ProfileStore.profile.collectAsState()
    val profile = profileState.values
    val state by Tunnel.state.collectAsState()
    val live by Tunnel.live.collectAsState()
    val busy by Tunnel.busy.collectAsState()
    val message by Tunnel.message.collectAsState()
    val share by ShareService.state.collectAsState()
    val net by SuperNetwork.state.collectAsState()
    val ctx = LocalContext.current

    // Android's VPN prompt said no, or never opened (it refuses when another
    // VPN app is set to Always-on). Shown until the next tap on the switch.
    var refused by remember { mutableStateOf(false) }

    // One system dialog at a time: notifications → VPN permission → on.
    val askVpn = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        if (r.resultCode == Activity.RESULT_OK) {
            EventLog.add("VPN permission: granted")
            Tunnel.turnOn(ctx)
        } else {
            EventLog.add("VPN permission: declined, or Android never opened the prompt (result ${r.resultCode})")
            Tunnel.note(null)
            refused = true
        }
    }

    fun askVpnThenTurnOn() {
        val ask = Tunnel.permissionIntent()
        if (ask == null) {
            Tunnel.turnOn(ctx)
            return
        }
        EventLog.add("VPN permission: asking Android")
        Tunnel.note("Asking Android for permission to run the VPN…")
        try {
            askVpn.launch(ask)
        } catch (e: Exception) {
            EventLog.add("VPN permission: the prompt would not open: ${e.message}")
            Tunnel.note(null)
            refused = true
        }
    }

    val askNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        EventLog.add("Notifications: ${if (ok) "allowed" else "not allowed"}")
        askVpnThenTurnOn()
    }

    fun turnOn() {
        refused = false
        if (Build.VERSION.SDK_INT >= 33 &&
            ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            askVpnThenTurnOn()
        }
    }

    val connected = state is MqvpnState.Connected
    val starting = busy || state is MqvpnState.Connecting || state is MqvpnState.Reconnecting
    val on = connected || starting
    val onBackup by Tunnel.onBackup.collectAsState()
    val exit = config.backup?.takeIf { onBackup } ?: config.currentExit

    val subtitle = when (val s = state) {
        is MqvpnState.Connected -> {
            val up = live.lanes.count { it.inUse }
            val since = s.tunnelInfo.connectedAtMs
            val time = if (since > 0) " · " + formatDuration(System.currentTimeMillis() - since) else ""
            "Bonding $up ${if (up == 1) "line" else "lines"} through ${exit?.name ?: "your exit"}$time"
        }
        is MqvpnState.Connecting -> "Connecting to ${exit?.name ?: "your exit"}…"
        is MqvpnState.Reconnecting -> "Reconnecting in ${s.info.delaySec}s…"
        is MqvpnState.Error -> "Stopped: ${s.error.message}"
        else -> if (exit == null) "Add your exit server to start." else "Off. Every app uses the phone's normal connection."
    }

    Screen("Bondtun", subtitle) {
        // MARK: the switch
        Surface(
            onClick = { if (on) Tunnel.turnOff(ctx) else turnOn() },
            shape = RoundedCornerShape(26.dp),
            color = if (connected) Accent else PanelHigh,
            border = if (on && !connected) BorderStroke(1.dp, Accent) else null,
            modifier = Modifier.fillMaxWidth().height(96.dp),
        ) {
            Row(
                Modifier.fillMaxSize().padding(horizontal = 22.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    Icons.Filled.PowerSettingsNew,
                    contentDescription = null,
                    tint = if (connected) Color(0xFF00210F) else Accent,
                    modifier = Modifier.size(34.dp),
                )
                Spacer(Modifier.width(16.dp))
                Column(Modifier.weight(1f)) {
                    Text(
                        when {
                            connected -> "On"
                            on -> "Turning on…"
                            else -> "Off"
                        },
                        style = MaterialTheme.typography.headlineSmall,
                        fontWeight = FontWeight.Bold,
                        color = if (connected) Color(0xFF00210F) else Ink,
                    )
                    Text(
                        when {
                            connected && share.running -> "Bonding this phone and sharing its lines"
                            connected -> "Bonding this phone"
                            on -> "Tap to turn off"
                            else -> "Tap to bond this phone and share its lines"
                        },
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (connected) Color(0xFF00210F) else Dim,
                    )
                }
            }
        }
        if (onBackup && on) {
            val main = config.currentExit?.name ?: "your server"
            Banner(
                if (connected) "On your backup server, ${exit?.name}: $main didn't answer."
                else "$main didn't answer: trying your backup server, ${exit?.name}.",
                action = "Go back",
                color = Warn,
            ) { Tunnel.reconnect("Going back to $main…") }
        }
        // MARK: Bond Tun / Faxe Tun
        val faxe = profile.string(K.mode).lowercase() == "faxe-tun"
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            ModeButton("Bond Tun", selected = !faxe, Modifier.weight(1f)) { ProfileStore.set(K.mode, null) }
            ModeButton("Faxe Tun", selected = faxe, Modifier.weight(1f)) { ProfileStore.set(K.mode, "faxe-tun") }
        }
        Text(
            when {
                !faxe -> "Bond Tun: packets inside the tunnel are line-sized, as before."
                exit?.relayed == true -> "Faxe Tun: this exit goes through your server, so it runs as Bond Tun here."
                else -> "Faxe Tun: TCP moves in packets up to ${profile.string(K.faxeMTU)} inside the tunnel, so the " +
                    "phone does less work. Turns the TCP lane on."
            },
            style = MaterialTheme.typography.bodySmall,
            color = Dim,
        )
        message?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = Warn) }
        if (refused && !connected && !starting) {
            Banner(
                "Android didn't let Bondtun start a VPN. Usually another VPN app (L×Box, sing-box) is set to " +
                    "Always-on: open VPN settings, tap the gear next to it, turn off Always-on VPN, then try again.",
                action = "VPN settings",
                color = Bad,
            ) {
                runCatching {
                    ctx.startActivity(Intent(Settings.ACTION_VPN_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }
            }
        }
        if (state is MqvpnState.Error) {
            Text(
                "Check the server in Location. More → Log shows each step.",
                style = MaterialTheme.typography.bodySmall,
                color = Dim,
            )
        }
        if (exit == null) {
            Banner("No exit server yet.", action = "Add one", color = Sky) { openLocation() }
        }
        if (profile.bool(K.share) && profile.teamKey.isBlank()) {
            Banner("Set the team key so your iPhones and iPad can use this phone's lines.", action = "Profile", color = Sky) {
                openProfile()
            }
        }

        // MARK: test mode
        val tried by TestMode.values.collectAsState()
        if (tried.isNotEmpty()) {
            Panel("Test mode") {
                ActionRow("${tried.size} settings live, not saved", "Profile → Test mode to see or change them")
                RowDivider()
                Row(Modifier.padding(horizontal = 8.dp)) {
                    TextButton(onClick = { TestMode.keep() }) { Text("Keep") }
                    Spacer(Modifier.weight(1f))
                    TextButton(onClick = { TestMode.undo() }) { Text("Undo", color = Bad) }
                }
            }
        }

        // MARK: live numbers
        if (connected || state is MqvpnState.Reconnecting || state is MqvpnState.Connecting) {
            Panel("Right now") {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
                    BigStat("Download", formatBps(live.downBps), Modifier.weight(1f))
                    BigStat("Upload", formatBps(live.upBps), Modifier.weight(1f))
                }
                RowDivider()
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
                    SmallStat(
                        "Packet loss",
                        String.format(Locale.US, "%.1f%%", live.lossPct),
                        Modifier.weight(1f),
                        if (live.lossPct >= 5) Bad else if (live.lossPct >= 1) Warn else Ink,
                    )
                    SmallStat("Delay", "${live.rttMs} ms", Modifier.weight(1f))
                    SmallStat("Total", "↓${formatBytes(live.rxBytes)} ↑${formatBytes(live.txBytes)}", Modifier.weight(1.4f))
                }
            }

            val total = live.lanes.sumOf { it.downBps + it.upBps }
            Panel("Lines", footer = "Scheduler ${profile.string(K.scheduler)}, path-mtu ${profile.string(K.pathMTU)}. Change them in Profile → Engine.") {
                if (live.lanes.isEmpty()) {
                    ActionRow("Waiting for lines…", "Wi-Fi and cellular join as soon as Android hands them over.")
                }
                live.lanes.forEachIndexed { i, lane ->
                    if (i > 0) RowDivider()
                    LaneRow(lane, if (total > 0) ((lane.downBps + lane.upBps) / total).toFloat() else 0f)
                }
                if (profile.borrowCellular && live.lanes.none { it.isBorrowed }) {
                    RowDivider()
                    if (profile.borrowTeamKey.isEmpty()) {
                        ActionRow("Borrowing needs the team key", "Profile → Team key", titleColor = Warn, onClick = openProfile)
                    } else {
                        ActionRow(
                            "No iPhone cellular to borrow yet",
                            "On the iPhone: join this phone's Wi-Fi hotspot, connect Bondtun, and turn on Lines → Share this device's cellular. The Links tab shows what was found.",
                        )
                    }
                }
            }
        }

        // MARK: location + sharing
        Panel("Location") {
            ActionRow(
                exit?.let { "${it.flag}  ${it.name}" } ?: "No exit server",
                exit?.let { if (it.relayed) "Through your server" else "${it.host}:${it.port}" }
                    ?: "Tap to add the server link",
                value = "Change",
                onClick = openLocation,
            )
        }
        Panel("Sharing with your devices") {
            val st = share.stats
            when {
                !profile.bool(K.share) -> ActionRow("Off", "Turned off in Profile → Lines → share", onClick = openProfile)
                !profile.canShare -> ActionRow("Needs the team key", "Profile → Team key", onClick = openProfile)
                share.error != null -> ActionRow("Not running", share.error, titleColor = Bad, onClick = openProfile)
                !share.running -> ActionRow(
                    if (on) "Starting…" else "Off",
                    "Turns on with the switch.",
                )
                share.pausedForCall -> ActionRow(
                    "Paused for a call",
                    "Your devices use their own lines until 5 seconds after the call ends.",
                    titleColor = Warn,
                )
                else -> {
                    ActionRow(
                        "On as “${profile.deviceName}”",
                        if (st.devices.isEmpty()) "No device using it yet" else
                            "${st.devices.size} ${if (st.devices.size == 1) "device" else "devices"}: ${st.devices.joinToString()}",
                    )
                    RowDivider()
                    ActionRow("Lent through cellular", "↑ ${formatBytes(st.cellUp)}  ↓ ${formatBytes(st.cellDown)}")
                    if (profile.shareWifi) {
                        RowDivider()
                        ActionRow("Lent through Wi-Fi", "↑ ${formatBytes(st.wifiUp)}  ↓ ${formatBytes(st.wifiDown)}")
                    }
                    if (st.refused > 0) {
                        RowDivider()
                        ActionRow(
                            "Refused ${st.refused} requests",
                            "A device tried with a different team key.",
                            titleColor = Warn,
                        )
                    }
                }
            }
        }

        // MARK: the super network (SuperNetwork.kt)
        if (connected || net.devices.isNotEmpty()) {
            Panel(
                "Your network",
                footer = "Every device signed in to your server, wherever it is. Each one reaches the others at " +
                    "its tunnel address. A device borrowing lines finds the sharing ones on any local network " +
                    "the two have in common.",
            ) {
                when {
                    net.devices.isEmpty() && net.error != null ->
                        ActionRow("Not reached yet", net.error, titleColor = Warn)
                    net.devices.isEmpty() ->
                        ActionRow("Signing in…", "This phone says hello to your server every 15 seconds.")
                    else -> net.devices.forEachIndexed { i, d ->
                        if (i > 0) RowDivider()
                        ActionRow(
                            d.name + if (d.id == net.me) " · this phone" else "",
                            networkDetail(d),
                            titleColor = if (d.online) Ink else Dim,
                        )
                    }
                }
                if (net.devices.isNotEmpty() && net.error != null) {
                    RowDivider()
                    ActionRow("Last hello failed", net.error, titleColor = Warn)
                }
            }
        }
    }
}

/** One device of the super network, in a line or two. */
internal fun networkDetail(d: NetDevice): String {
    val kind = when (d.platform) {
        "ios" -> "iPhone"
        "ipados" -> "iPad"
        "android" -> "Android"
        else -> "Device"
    }
    val seen = when {
        d.online -> "online"
        d.seen < 3600 -> "seen ${d.seen / 60} min ago"
        d.seen < 86400 -> "seen ${d.seen / 3600} h ago"
        else -> "seen ${d.seen / 86400} d ago"
    }
    val parts = mutableListOf("$kind, $seen", "tunnel ${d.ip}")
    if (d.lan.isNotEmpty()) parts += "local " + d.lan.joinToString { "${it.ip}/${it.prefix}" }
    if (d.lines.isNotEmpty()) parts += "lines " + d.lines.joinToString()
    if (d.sharing) parts += "sharing its lines"
    return parts.joinToString(" · ")
}

@Composable
private fun BigStat(label: String, value: String, modifier: Modifier) {
    Column(modifier) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = Dim)
        Text(value, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold, color = Ink)
    }
}

@Composable
private fun SmallStat(label: String, value: String, modifier: Modifier, color: Color = Ink) {
    Column(modifier) {
        Text(label, style = MaterialTheme.typography.labelSmall, color = Dim)
        Text(value, style = MaterialTheme.typography.bodyMedium, color = color)
    }
}

@Composable
private fun ModeButton(title: String, selected: Boolean, modifier: Modifier, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(14.dp),
        color = if (selected) Accent else PanelHigh,
        border = if (selected) null else BorderStroke(1.dp, Accent.copy(alpha = 0.35f)),
        modifier = modifier.height(44.dp),
    ) {
        Box(contentAlignment = Alignment.Center) {
            Text(
                title,
                fontWeight = FontWeight.SemiBold,
                color = if (selected) Color(0xFF00210F) else Ink,
            )
        }
    }
}

@Composable
internal fun LaneRow(lane: LaneLive, share: Float) {
    val statusColor = when (lane.status) {
        1 -> Accent
        3 -> Sky
        0 -> Warn
        2 -> Warn
        else -> Bad
    }
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(
                if (lane.isCellular) Icons.Filled.SignalCellularAlt else Icons.Filled.Wifi,
                contentDescription = null,
                tint = statusColor,
                modifier = Modifier.size(20.dp),
            )
            Spacer(Modifier.width(10.dp))
            Text(lane.name, style = MaterialTheme.typography.bodyLarge, color = Ink, modifier = Modifier.weight(1f))
            Pill(lane.statusText, statusColor)
        }
        Spacer(Modifier.height(6.dp))
        Row {
            Text(
                "${lane.rttMs} ms   ↓ ${formatBps(lane.downBps)}   ↑ ${formatBps(lane.upBps)}",
                style = MaterialTheme.typography.bodySmall,
                color = Dim,
                modifier = Modifier.weight(1f),
            )
            Text(String.format(Locale.US, "%.0f%%", share * 100), style = MaterialTheme.typography.bodySmall, color = Dim)
        }
        Spacer(Modifier.height(6.dp))
        Meter(share, statusColor)
    }
}
