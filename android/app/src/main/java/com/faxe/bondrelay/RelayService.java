package com.faxe.bondrelay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import android.os.PowerManager;

import mobile.Lender;
import mobile.LenderHost;
import mobile.Mobile;

/**
 * Keeps the relay running in the background. It holds on to two networks at
 * once: the S26's own cellular line and its Wi-Fi (e.g. the AT&T hotspot box),
 * and pins each relayed socket to the one the iPhone asked for.
 */
public class RelayService extends Service {
    static final String CHANNEL = "relay";
    static volatile Lender relay;
    static volatile String status = "stopped";
    static volatile Network cell;
    static volatile Network wifi;

    private ConnectivityManager cm;
    private ConnectivityManager.NetworkCallback cellCb, wifiCb;
    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        goForeground();
        if (relay == null) {
            android.content.SharedPreferences prefs = getSharedPreferences("relay", MODE_PRIVATE);
            start(prefs.getString("team", ""), prefs.getString("name", android.os.Build.MODEL));
        }
        return START_STICKY;
    }

    private void goForeground() {
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CHANNEL, "Relay", NotificationManager.IMPORTANCE_LOW));
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE);
        Notification n = new Notification.Builder(this, CHANNEL)
                .setContentTitle("Bondtun Share is on")
                .setContentText("Your other devices can use this phone's lines")
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setContentIntent(open)
                .setOngoing(true)
                .build();
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } else {
            startForeground(1, n);
        }
    }

    private void start(String team, String name) {
        cm = getSystemService(ConnectivityManager.class);

        // Ask Android to keep cellular data up even while Wi-Fi is connected.
        cellCb = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network n) { cell = n; }
            @Override public void onLost(Network n) { if (n.equals(cell)) cell = null; }
        };
        cm.requestNetwork(new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build(), cellCb);

        // Track whatever Wi-Fi this phone is joined to (the AT&T box).
        wifiCb = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network n) { wifi = n; }
            @Override public void onLost(Network n) { if (n.equals(wifi)) wifi = null; }
        };
        cm.registerNetworkCallback(new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build(), wifiCb);

        PowerManager pm = getSystemService(PowerManager.class);
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "bondrelay:relay");
        wakeLock.acquire();
        WifiManager wm = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "bondrelay:wifi");
        wifiLock.acquire();

        LenderHost host = new LenderHost() {
            @Override
            public long uplinks() {
                return (cell != null ? 1 : 0) | (wifi != null ? 2 : 0);
            }

            @Override
            public boolean bind(long fd, long uplink) {
                Network n = uplink == 0 ? cell : wifi;
                if (n == null) return false;
                try (ParcelFileDescriptor pfd = ParcelFileDescriptor.fromFd((int) fd)) {
                    n.bindSocket(pfd.getFileDescriptor());
                    return true;
                } catch (Exception e) {
                    return false;
                }
            }
        };
        try {
            relay = Mobile.startLender("0.0.0.0:4600", team, name, host);
            status = "running";
        } catch (Exception e) {
            status = "failed to start: " + e.getMessage();
            stopSelf();
        }
    }

    @Override
    public void onDestroy() {
        if (relay != null) {
            relay.close();
            relay = null;
        }
        status = "stopped";
        try { if (cm != null && cellCb != null) cm.unregisterNetworkCallback(cellCb); } catch (Exception ignored) { }
        try { if (cm != null && wifiCb != null) cm.unregisterNetworkCallback(wifiCb); } catch (Exception ignored) { }
        cell = null;
        wifi = null;
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
        super.onDestroy();
    }
}
