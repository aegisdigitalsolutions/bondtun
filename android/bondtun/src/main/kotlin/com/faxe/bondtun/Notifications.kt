package com.faxe.bondtun

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import com.faxe.bondtun.ui.MainActivity

object Notifications {
    const val TUNNEL_CHANNEL = "tunnel"
    const val SHARE_CHANNEL = "share"
    const val TUNNEL_ID = 1
    const val SHARE_ID = 2

    fun ensureChannels(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        nm.createNotificationChannel(
            NotificationChannel(TUNNEL_CHANNEL, "Bonding", NotificationManager.IMPORTANCE_LOW),
        )
        nm.createNotificationChannel(
            NotificationChannel(SHARE_CHANNEL, "Sharing lines", NotificationManager.IMPORTANCE_LOW),
        )
    }

    fun build(ctx: Context, channel: String, title: String, text: String): Notification {
        val open = PendingIntent.getActivity(
            ctx, 0,
            Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(ctx, channel)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_stat_bondtun)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    fun post(ctx: Context, id: Int, n: Notification) {
        ctx.getSystemService(NotificationManager::class.java)?.notify(id, n)
    }

    fun cancel(ctx: Context, id: Int) {
        ctx.getSystemService(NotificationManager::class.java)?.cancel(id)
    }

    fun foreground(service: Service, id: Int, n: Notification) {
        if (Build.VERSION.SDK_INT >= 34) {
            service.startForeground(id, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            service.startForeground(id, n)
        }
    }
}

class BondtunApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        ConfigStore.init(this)
        // after ConfigStore: the first profile is made from the settings saved there
        ProfileStore.init(this)
        ServerControl.init(this)
        Notifications.ensureChannels(this)
        Tunnel.init(this)
        SuperNetwork.init(this, Tunnel.appScope)
        SimLines.init(this, Tunnel.appScope)
    }
}
