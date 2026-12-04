// The VPN service: the mqvpn engine runs the multipath tunnel; this class
// decides what goes into it (every app except the skip list, every address
// except Go direct and the local network) and keeps the notification.
package com.faxe.bondtun

import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.IpPrefix
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import com.faxe.bondtun.ui.MainActivity
import com.mqvpn.sdk.core.MqvpnVpnService
import com.mqvpn.sdk.core.model.MqvpnConfig
import com.mqvpn.sdk.core.model.MqvpnState
import com.mqvpn.sdk.core.model.TunnelInfo

class BondtunVpnService : MqvpnVpnService() {

    override fun onCreate() {
        super.onCreate()
        Notifications.ensureChannels(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // From the app, or (no extra) Android restarting an Always-on VPN with the last config.
        val config = resolveConfig(intent) ?: run {
            stopSelf()
            return START_NOT_STICKY
        }
        Notifications.foreground(this, Notifications.TUNNEL_ID, notification("Connecting…"))
        startTunnel(config)
        return START_STICKY
    }

    override fun onCreateTun(info: TunnelInfo, config: MqvpnConfig): ParcelFileDescriptor {
        val app = ConfigStore.config.value
        val strict = app.mode == Mode.SECURITY
        val b = Builder()
            .setSession("Bondtun")
            .addAddress(info.assignedIp, info.prefix)
            .setMtu(info.mtu)
            .setBlocking(true)
        // Without this Android calls the tunnel metered whenever cellular is
        // one of its lines, and video apps drop their quality.
        b.setMetered(false)

        b.addRoute("0.0.0.0", 0)
        val ip6 = info.assignedIp6
        if (info.hasV6 && ip6 != null) b.addAddress(ip6, info.prefix6)
        // IPv6 always goes into the tunnel. When the exit has no IPv6 it is
        // dropped there and apps use IPv4, instead of slipping around the
        // bond on a single line.
        b.addRoute("::", 0)

        for (dns in config.dnsServers) {
            if (dns.contains(':') && !info.hasV6) continue
            try {
                b.addDnsServer(dns)
            } catch (e: IllegalArgumentException) {
                Log.w(TAG, "skipping DNS server $dns")
            }
        }

        // This app's own sockets (line sharing) are pinned to a line and never
        // belong in the tunnel.
        skip(b, packageName)
        if (!strict) app.skipApps.forEach { skip(b, it) }

        if (Build.VERSION.SDK_INT >= 33) {
            val outside = buildList {
                if (app.engine.lanBypass) addAll(LOCAL_RANGES)
                if (!strict) {
                    addAll(app.directCidrs())
                    addAll(app.resolvedDirect)
                }
            }.distinct()
            for (c in outside) {
                val (addr, len) = Cidr.parse(c) ?: continue
                try {
                    b.excludeRoute(IpPrefix(addr, len))
                } catch (e: Exception) {
                    Log.w(TAG, "could not keep $c outside: ${e.message}")
                }
            }
            // the tunnel's own subnet stays inside even when private ranges skip it
            if (app.engine.lanBypass && info.prefix in 8..30) {
                Cidr.parse("${info.assignedIp}/${info.prefix}")?.let { (addr, len) ->
                    try {
                        b.addRoute(IpPrefix(addr, len))
                    } catch (e: Exception) {
                        Log.w(TAG, "tunnel subnet route: ${e.message}")
                    }
                }
            }
        }

        b.setConfigureIntent(
            PendingIntent.getActivity(
                this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
            ),
        )
        return b.establish() ?: throw IllegalStateException("VPN permission denied")
    }

    private fun skip(b: Builder, pkg: String) {
        try {
            b.addDisallowedApplication(pkg)
        } catch (e: PackageManager.NameNotFoundException) {
            Log.w(TAG, "skip list: $pkg is not installed")
        }
    }

    override fun onVpnStateChanged(newState: MqvpnState) {
        when (newState) {
            is MqvpnState.Connected -> {
                val app = ConfigStore.config.value
                val exit = app.currentExit?.name ?: "exit server"
                Notifications.post(this, Notifications.TUNNEL_ID, notification("${app.mode.title} · through $exit"))
            }
            is MqvpnState.Reconnecting ->
                Notifications.post(this, Notifications.TUNNEL_ID, notification("Reconnecting…"))
            is MqvpnState.Disconnected, is MqvpnState.Error -> {
                // Error details stay on the Home screen; the notification must not outlive the service.
                stopForeground(STOP_FOREGROUND_REMOVE)
                Notifications.cancel(this, Notifications.TUNNEL_ID)
                stopSelf()
            }
            else -> {}
        }
    }

    override fun onLog(level: Int, message: String) {
        when (level) {
            0 -> Log.d(TAG, message)
            1 -> Log.i(TAG, message)
            2 -> Log.w(TAG, message)
            else -> Log.e(TAG, message)
        }
    }

    override fun onReconnectScheduled(delaySec: Int) {
        Notifications.post(this, Notifications.TUNNEL_ID, notification("Reconnecting in ${delaySec}s…"))
    }

    private fun notification(text: String) =
        Notifications.build(this, Notifications.TUNNEL_CHANNEL, "Bondtun", text)

    companion object {
        private const val TAG = "Bondtun"
    }
}
