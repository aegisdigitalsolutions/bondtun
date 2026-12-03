package com.faxe.bondrelay;

import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Collections;

public class MainActivity extends Activity {
    static final String DEFAULT_SERVER = "104.64.96.147:4443";

    private final Handler ui = new Handler(Looper.getMainLooper());
    private TextView statusView;
    private Button toggle;
    private EditText serverField;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        SharedPreferences prefs = getSharedPreferences("relay", MODE_PRIVATE);
        int pad = (int) (16 * getResources().getDisplayMetrics().density);

        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, pad * 2, pad, pad);

        TextView title = new TextView(this);
        title.setText("Bondtun Relay");
        title.setTextSize(26);
        col.addView(title);

        TextView help = new TextView(this);
        help.setText("Lets your iPhone's Bondtun use this phone's T-Mobile line and its Wi-Fi "
                + "(e.g. the AT&T box) as separate bonded paths. Keep the hotspot on, join the "
                + "AT&T box on Wi-Fi, tap Start. In Bondtun on the iPhone set S26 link = Relay app.");
        help.setPadding(0, pad / 2, 0, pad);
        col.addView(help);

        serverField = new EditText(this);
        serverField.setHint("bond server ip:port");
        serverField.setText(prefs.getString("server", DEFAULT_SERVER));
        serverField.setSingleLine(true);
        col.addView(serverField);

        toggle = new Button(this);
        toggle.setOnClickListener(v -> {
            if (RelayService.relay == null) {
                String s = serverField.getText().toString().trim();
                prefs.edit().putString("server", s).apply();
                Intent i = new Intent(this, RelayService.class).putExtra("server", s);
                startForegroundService(i);
            } else {
                stopService(new Intent(this, RelayService.class));
            }
            ui.postDelayed(this::refresh, 500);
        });
        col.addView(toggle);

        Button battery = new Button(this);
        battery.setText("Allow running in background (battery)");
        battery.setOnClickListener(v -> {
            PowerManager pm = getSystemService(PowerManager.class);
            if (!pm.isIgnoringBatteryOptimizations(getPackageName())) {
                startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:" + getPackageName())));
            }
        });
        col.addView(battery);

        statusView = new TextView(this);
        statusView.setTypeface(Typeface.MONOSPACE);
        statusView.setTextSize(13);
        statusView.setTextIsSelectable(true);
        statusView.setPadding(0, pad, 0, 0);
        col.addView(statusView);

        ScrollView sv = new ScrollView(this);
        sv.addView(col);
        setContentView(sv);

        if (Build.VERSION.SDK_INT >= 33) {
            requestPermissions(new String[]{"android.permission.POST_NOTIFICATIONS"}, 1);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        refresh();
    }

    @Override
    protected void onPause() {
        super.onPause();
        ui.removeCallbacksAndMessages(null);
    }

    private void refresh() {
        boolean running = RelayService.relay != null;
        toggle.setText(running ? "Stop" : "Start");
        StringBuilder sb = new StringBuilder();
        sb.append("Relay: ").append(RelayService.status).append("\n");
        sb.append("Cellular line: ").append(RelayService.cell != null ? "connected" : "not available").append("\n");
        sb.append("Wi-Fi uplink:  ").append(RelayService.wifi != null ? "connected" : "not joined").append("\n");
        sb.append("This phone's addresses (hotspot one goes in Bondtun if auto fails):\n");
        sb.append(addresses()).append("\n");
        if (running) {
            try { sb.append(RelayService.relay.stats()); } catch (Exception ignored) { }
        }
        statusView.setText(sb.toString());
        ui.removeCallbacksAndMessages(null);
        ui.postDelayed(this::refresh, 2000);
    }

    private static String addresses() {
        StringBuilder sb = new StringBuilder();
        try {
            for (NetworkInterface ni : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!ni.isUp() || ni.isLoopback()) continue;
                for (InetAddress a : Collections.list(ni.getInetAddresses())) {
                    if (a instanceof Inet4Address) {
                        sb.append("  ").append(ni.getName()).append("  ").append(a.getHostAddress()).append("\n");
                    }
                }
            }
        } catch (Exception ignored) { }
        return sb.toString();
    }
}
