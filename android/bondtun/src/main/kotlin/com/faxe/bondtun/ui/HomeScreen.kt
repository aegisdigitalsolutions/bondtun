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
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.Call
import androidx.compose.material.icons.filled.CreditCard
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.SignalCellularAlt
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.EventLog
import com.faxe.bondtun.LaneLive
import com.faxe.bondtun.Mode
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.Tunnel
import com.mqvpn.sdk.core.model.MqvpnState
import java.util.Locale

val Mode.icon: ImageVector
    get() = when (this) {
        Mode.SPEED -> Icons.Filled.Bolt
        Mode.CALLS -> Icons.Filled.Call
        Mode.MONEY -> Icons.Filled.CreditCard
        Mode.SECURITY -> Icons.Filled.Lock
    }

@Composable
fun HomeScreen(openLines: () -> Unit, openLocation: () -> Unit) {
    val config by ConfigStore.config.collectAsState()
    val state by Tunnel.state.collectAsState()
    val live by Tunnel.live.collectAsState()
    val busy by Tunnel.busy.collectAsState()
    val message by Tunnel.message.collectAsState()
    val applied by Tunnel.applied.collectAsState()
    val share by ShareService.state.collectAsState()
    val ctx = LocalContext.current

    // Android's VPN prompt said no, or never opened (it refuses when another
    // VPN app is set to Always-on). Shown until the next Connect.
    var refused by remember { mutableStateOf(false) }

    // One system dialog at a time, chained like the stock mqvpn app:
    // notifications → VPN permission → connect.
    val askVpn = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        if (r.resultCode == Activity.RESULT_OK) {
            EventLog.add("VPN permission: granted")
            Tunnel.connect()
        } else {
            EventLog.add("VPN permission: declined, or Android never opened the prompt (result ${r.resultCode})")
            Tunnel.note(null)
            refused = true
        }
    }

    fun askVpnThenConnect() {
        val ask = Tunnel.permissionIntent()
        if (ask == null) {
            EventLog.add("VPN permission: already granted")
            Tunnel.connect()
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
        askVpnThenConnect()
    }

    fun connect() {
        refused = false
        if (Build.VERSION.SDK_INT >= 33 &&
            ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            askVpnThenConnect()
        }
    }

    val connected = state is MqvpnState.Connected
    val starting = busy || state is MqvpnState.Connecting || state is MqvpnState.Reconnecting
    val exit = config.currentExit
    val pending = connected && applied != null && applied != Tunnel.settingsKey(config)

    val subtitle = when (val s = state) {
        is MqvpnState.Connected -> {
            val up = live.lanes.count { it.status == 1 }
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
        // MARK: connect
        Surface(
            onClick = { if (connected || starting) Tunnel.disconnect() else connect() },
            shape = RoundedCornerShape(22.dp),
            color = if (connected) Accent else PanelHigh,
            border = if (starting && !connected) BorderStroke(1.dp, Accent) else null,
            modifier = Modifier.fillMaxWidth().height(76.dp),
        ) {
            Row(
                Modifier.fillMaxSize(),
                horizontalArrangement = Arrangement.Center,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    Icons.Filled.PowerSettingsNew,
                    contentDescription = null,
                    tint = if (connected) Color(0xFF00210F) else Accent,
                    modifier = Modifier.size(28.dp),
                )
                Spacer(Modifier.width(12.dp))
                Text(
                    when {
                        connected -> "Disconnect"
                        starting -> "Connecting… (tap to stop)"
                        else -> "Connect"
                    },
                    style = MaterialTheme.typography.titleLarge,
                    fontWeight = FontWeight.SemiBold,
                    color = if (connected) Color(0xFF00210F) else Ink,
                )
            }
        }
        message?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = Warn) }
        if (refused && !connected && !starting) {
            Banner(
                "Android didn't let Bondtun start a VPN. Usually another VPN app (L×Box, sing-box) is set to " +
                    "Always-on: open VPN settings, tap the gear next to it, turn off Always-on VPN, then tap Connect.",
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
                "Check the server in Location. If it keeps failing, run tools/exit-server.sh on the server.",
                style = MaterialTheme.typography.bodySmall,
                color = Dim,
            )
        }
        if (pending) {
            Banner("Settings changed. Reconnect to use them.", action = "Reconnect") {
                Tunnel.reconnect("Reconnecting with your new settings…")
            }
        }
        if (exit == null) {
            Banner("No exit server yet.", action = "Add one", color = Sky) { openLocation() }
        }

        // MARK: modes
        Panel("Mode", footer = config.mode.summary) {
            Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    ModeTile(Mode.SPEED, config.mode, Modifier.weight(1f))
                    ModeTile(Mode.CALLS, config.mode, Modifier.weight(1f))
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    ModeTile(Mode.MONEY, config.mode, Modifier.weight(1f))
                    ModeTile(Mode.SECURITY, config.mode, Modifier.weight(1f))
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
                RowDivider()
                Text(
                    "Packets ${live.sent} sent · ${live.recv} received · ${live.lost} lost",
                    style = MaterialTheme.typography.bodySmall,
                    color = Dim,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
                )
            }

            val total = live.lanes.sumOf { it.downBps + it.upBps }
            Panel(
                "Lanes",
                footer = "Each line is a lane. Speed spreads traffic over every Active lane; Standby lanes wait " +
                    "until another drops.",
            ) {
                if (live.lanes.isEmpty()) {
                    ActionRow("Waiting for lines…", "Wi-Fi and cellular join as soon as Android hands them over.")
                }
                live.lanes.forEachIndexed { i, lane ->
                    if (i > 0) RowDivider()
                    LaneRow(lane, if (total > 0) ((lane.downBps + lane.upBps) / total).toFloat() else 0f)
                }
            }
        }

        // MARK: location + sharing
        Panel("Exit") {
            ActionRow(
                exit?.name ?: "No exit server",
                exit?.let { "${it.host}:${it.port}" } ?: "Tap to add the server link",
                value = "Change",
                onClick = openLocation,
            )
        }
        Panel("Sharing with your devices") {
            when {
                !config.lines.share -> ActionRow(
                    "Off",
                    "Turn it on so your iPhones and iPad can bond this phone's lines too.",
                    value = "Set up",
                    onClick = openLines,
                )
                share.error != null -> ActionRow("Not running", share.error, titleColor = Bad, onClick = openLines)
                else -> {
                    val st = share.stats
                    val who = if (st.devices.isEmpty()) "No device using it yet" else
                        "${st.devices.size} ${if (st.devices.size == 1) "device" else "devices"}: ${st.devices.joinToString()}"
                    ActionRow(
                        "On as “${config.lines.deviceName}”",
                        who,
                        value = "Lines",
                        onClick = openLines,
                    )
                    RowDivider()
                    ActionRow(
                        "Lent through cellular",
                        "↑ ${formatBytes(st.cellUp)}  ↓ ${formatBytes(st.cellDown)}",
                    )
                    if (config.lines.shareWifi) {
                        RowDivider()
                        ActionRow(
                            "Lent through Wi-Fi",
                            "↑ ${formatBytes(st.wifiUp)}  ↓ ${formatBytes(st.wifiDown)}",
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ModeTile(mode: Mode, current: Mode, modifier: Modifier) {
    val selected = mode == current
    Surface(
        onClick = {
            if (!selected) {
                ConfigStore.update { it.copy(mode = mode) }
                Tunnel.reconnect("Switching to ${mode.title}…")
            }
        },
        shape = RoundedCornerShape(14.dp),
        color = if (selected) AccentSoft else PanelHigh,
        border = if (selected) BorderStroke(1.dp, Accent) else null,
        modifier = modifier.height(64.dp),
    ) {
        Row(
            Modifier.fillMaxSize().padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(mode.icon, contentDescription = null, tint = if (selected) Accent else Dim)
            Spacer(Modifier.width(10.dp))
            Text(
                mode.title,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                color = Ink,
            )
        }
    }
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
private fun LaneRow(lane: LaneLive, share: Float) {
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
