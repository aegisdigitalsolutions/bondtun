// The VPN service: the mqvpn engine runs the multipath tunnel; this class
// decides what goes into it (every app except the skip list, every address
// except Go direct and the local network) and keeps the notification.
package com.faxe.bondtun

import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.IpPrefix
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.util.Log
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.ui.MainActivity
import com.mqvpn.sdk.core.MqvpnVpnService
import com.mqvpn.sdk.core.model.MqvpnConfig
import com.mqvpn.sdk.core.model.MqvpnState
import com.mqvpn.sdk.core.model.TunnelInfo

class BondtunVpnService : MqvpnVpnService() {

    // The CPU stays awake while the tunnel runs. With the screen off Android
    // lets it doze between alarms, and the engine's timers (pacing, loss
    // detection, keepalives, reconnects) slip with it: lines look dead that
    // aren't, and calls stutter. ShareService holds one for lending; this
    // one is for the tunnel itself. Released when the service ends.
    private var wakeLock: PowerManager.WakeLock? = null

    // Server down (profile go-direct-after): once reconnecting has lasted
    // that long, the tunnel interface is replaced by one with no routes, so
    // traffic goes direct; the next connection's interface (onCreateTun)
    // puts the routes back and this one is closed.
    private val handler = Handler(Looper.getMainLooper())
    private var loggedBackup = false // engine thread
    @Volatile private var lastInfo: TunnelInfo? = null
    private var directTun: ParcelFileDescriptor? = null   // guarded by this
    private var fallbackArmed = false                      // main thread
    private val goDirect = Runnable { goDirectNow() }

    override fun onCreate() {
        super.onCreate()
        Notifications.ensureChannels(this)
        wakeLock = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "bondtun:tunnel")
            ?.apply {
                setReferenceCounted(false)
                acquire()
            }
        EventLog.add("Tunnel service: keeping the CPU awake while it runs" + if (wakeLock == null) " (refused)" else "")
    }

    override fun onDestroy() {
        handler.removeCallbacks(goDirect)
        closeDirect(null)
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }

    private fun armFallback() {
        val sec = ProfileStore.values.goDirectAfterSec
        if (sec <= 0 || fallbackArmed) return
        fallbackArmed = true
        handler.postDelayed(goDirect, sec * 1000L)
    }

    private fun disarmFallback() {
        handler.removeCallbacks(goDirect)
        fallbackArmed = false
    }

    private fun goDirectNow() {
        fallbackArmed = false
        if (Tunnel.state.value is MqvpnState.Connected) return
        if (isLockdownEnabled) {
            EventLog.add("Fallback: Block connections without VPN is on, so traffic can't go direct; waiting for the server")
            return
        }
        val info = lastInfo ?: return
        val made = synchronized(this) {
            if (directTun != null) return
            directTun = try {
                Builder()
                    .setSession("Bondtun (direct)")
                    .addAddress(info.assignedIp, info.prefix)
                    .setMtu(info.mtu)
                    .setBlocking(true)
                    .establish()
            } catch (e: Exception) {
                EventLog.add("Fallback: Android refused the direct interface: ${e.message}")
                null
            }
            directTun != null
        }
        if (!made) return
        EventLog.add("Fallback: server unreachable for ${ProfileStore.values.goDirectAfterSec} s, traffic goes direct (outside the tunnel) until it's back")
        Notifications.post(this, Notifications.TUNNEL_ID, notification("Server unreachable · going direct for now"))
    }

    /** The direct interface's job is over: [why] goes in the log (null: say nothing). */
    private fun closeDirect(why: String?) {
        val old = synchronized(this) { directTun.also { directTun = null } } ?: return
        runCatching { old.close() }
        if (why != null) EventLog.add(why)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Foreground first, always: a service started with startForegroundService
        // that stops before calling startForeground crashes the app.
        Notifications.foreground(this, Notifications.TUNNEL_ID, notification("Connecting…"))
        // From the app, or (no extra) Android restarting an Always-on VPN with the last config.
        val config = resolveConfig(intent) ?: run {
            EventLog.add("Tunnel service: started without settings, stopping")
            Tunnel.note("The tunnel didn't get its settings. Tap Connect again.")
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        EventLog.add(
            // the SDK's (internal) MqvpnManager.EXTRA_CONFIG_JSON
            if (intent?.hasExtra("mqvpn_config_json") == true) "Tunnel service: starting"
            else "Tunnel service: restarted by Android with the last settings",
        )
        startTunnel(config)
        return START_STICKY
    }

    override fun onCreateTun(info: TunnelInfo, config: MqvpnConfig): ParcelFileDescriptor {
        lastInfo = info
        val profile = ProfileStore.values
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
        // the profile's ipv6 setting: use the server's IPv6 address, or keep IPv6 blocked
        val useV6 = info.hasV6 && ip6 != null && profile.bool(K.ipv6)
        if (useV6) b.addAddress(ip6!!, info.prefix6)
        // IPv6 always goes into the tunnel. Without an IPv6 address there it
        // is dropped and apps use IPv4, instead of slipping around the bond
        // on a single line.
        b.addRoute("::", 0)

        for (dns in config.dnsServers) {
            if (dns.contains(':') && !useV6) continue
            try {
                b.addDnsServer(dns)
            } catch (e: IllegalArgumentException) {
                Log.w(TAG, "skipping DNS server $dns")
            }
        }

        // On Android 13+ the tunnel excludes the private ranges below and adds
        // its own subnet back, so this app's own sockets land where they should
        // on their own: the engine's line sockets and the line-sharing sockets
        // are pinned to a physical network (Network.bindSocket), sharing replies
        // to LAN peers fall in the excluded private ranges and leave on Wi-Fi,
        // and the super-network check-in to the tunnel gateway goes into the
        // tunnel. So the app stays in the tunnel and this device joins the super
        // network. On Android 12 and older we can't exclude routes, so keep the
        // whole app out (this device then won't appear on the super network).
        if (Build.VERSION.SDK_INT < 33) skip(b, packageName)
        profile.skipApps.forEach { skip(b, it) }

        val inside = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33) {
            // printers, casting and this phone's hotspot stay outside the tunnel
            for (c in LOCAL_RANGES) {
                val (addr, len) = Cidr.parse(c) ?: continue
                try {
                    b.excludeRoute(IpPrefix(addr, len))
                } catch (e: Exception) {
                    Log.w(TAG, "could not keep $c outside: ${e.message}")
                }
            }
            // The tunnel's own addresses stay inside even though 10/8 skips it:
            // the server's agent (the super network) and your other devices.
            // The server assigns a /32, so these come from Bondtun's subnets
            // (TunnelRanges.kt), not from info.prefix.
            for (c in tunnelRanges(info.assignedIp)) {
                val (addr, len) = Cidr.parse(c) ?: continue
                try {
                    b.addRoute(IpPrefix(addr, len))
                    inside += c
                } catch (e: Exception) {
                    Log.w(TAG, "tunnel route $c: ${e.message}")
                }
            }
        }

        b.setConfigureIntent(
            PendingIntent.getActivity(
                this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
            ),
        )
        val tun = b.establish()
        if (tun == null) {
            EventLog.add("Tunnel: Android refused to create the VPN interface (VPN permission was taken away)")
            throw IllegalStateException("VPN permission denied")
        }
        // the routes are back: the direct interface (go-direct-after) is done
        closeDirect("Fallback: the server is back, traffic goes through the tunnel again")
        EventLog.add(
            "Tunnel: interface up, ${info.assignedIp}/${info.prefix}, MTU ${info.mtu}, " +
                "IPv6 ${if (useV6) "yes" else if (info.hasV6) "blocked (profile ipv6 = false)" else "no"}, " +
                "DNS ${config.dnsServers.joinToString()}, ${profile.skipApps.size} apps skip" +
                (if (inside.isNotEmpty()) ", kept inside: ${inside.joinToString()}" else ""),
        )
        // for More → Staying connected
        VpnFlags.alwaysOn = isAlwaysOn
        VpnFlags.lockdown = isLockdownEnabled
        return tun
    }

    private fun skip(b: Builder, pkg: String) {
        try {
            b.addDisallowedApplication(pkg)
        } catch (e: PackageManager.NameNotFoundException) {
            Log.w(TAG, "skip list: $pkg is not installed")
        }
    }

    override fun onVpnStateChanged(newState: MqvpnState) {
        if (newState is MqvpnState.Connected) {
            // engine-patches.sh 13: what the server did with this phone's BBR numbers
            val ti = newState.tunnelInfo
            com.faxe.bondtun.profile.CcStatus.live =
                com.faxe.bondtun.profile.CcStatus.Live(ti.ccSent, ti.ccServer, ti.ccRefusedHere)
            ti.ccServer?.let { EventLog.add("Server's BBR numbers for this phone: $it") }
            if (ti.ccRefusedHere.isNotEmpty()) EventLog.add("BBR numbers not possible here: ${ti.ccRefusedHere.joinToString()}")
        } else if (newState is MqvpnState.Disconnected) {
            com.faxe.bondtun.profile.CcStatus.live = null
        }
        EventLog.add(
            "State: " + when (newState) {
                is MqvpnState.Connected ->
                    "connected (server scheduler ${newState.tunnelInfo.serverScheduler ?: "default"})"
                is MqvpnState.Reconnecting -> "reconnecting in ${newState.info.delaySec}s"
                is MqvpnState.Error -> "error ${newState.error.javaClass.simpleName}: ${newState.error.message}"
                is MqvpnState.Connecting -> "connecting"
                else -> "off"
            },
        )
        if (newState !is MqvpnState.Disconnected) Tunnel.note(null)
        handler.post {
            when (newState) {
                is MqvpnState.Reconnecting -> armFallback()
                is MqvpnState.Connected -> disarmFallback()
                is MqvpnState.Disconnected, is MqvpnState.Error -> { disarmFallback(); closeDirect(null) }
                else -> {}
            }
        }
        when (newState) {
            is MqvpnState.Connected -> {
                val exit = Tunnel.exitInUse?.name ?: "exit server"
                if (Tunnel.onBackup.value != loggedBackup) {
                    loggedBackup = Tunnel.onBackup.value
                    EventLog.add(if (loggedBackup) "Switched to the backup server, $exit" else "Back on the main server, $exit")
                }
                Notifications.post(this, Notifications.TUNNEL_ID, notification("Bonding · through $exit"))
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
        if (level >= 1) EventLog.add("engine: $message")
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
