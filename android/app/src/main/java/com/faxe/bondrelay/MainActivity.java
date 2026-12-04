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
    private final Handler ui = new Handler(Looper.getMainLooper());
    private TextView statusView;
    private Button toggle;
    private EditText teamField;
    private EditText nameField;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        SharedPreferences prefs = getSharedPreferences("relay", MODE_PRIVATE);
        int pad = (int) (16 * getResources().getDisplayMetrics().density);

        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, pad * 2, pad, pad);

        TextView title = new TextView(this);
        title.setText("Bondtun Share");
        title.setTextSize(26);
        col.addView(title);

        TextView help = new TextView(this);
        help.setText("Lets your iPhone and iPad bond this phone's lines: its cellular line, and its "
                + "Wi-Fi uplink if it is joined to one (e.g. the AT&T box). Keep the hotspot on, "
                + "use the same Team key here and in Bondtun on the other devices, tap Start. "
                + "Bondtun finds this phone by itself.");
        help.setPadding(0, pad / 2, 0, pad);
        col.addView(help);

        TextView teamLabel = new TextView(this);
        teamLabel.setText("Team key (same as in Bondtun → Lines → Team key)");
        col.addView(teamLabel);
        teamField = new EditText(this);
        teamField.setHint("team key");
        teamField.setText(prefs.getString("team", ""));
        teamField.setSingleLine(true);
        col.addView(teamField);

        TextView nameLabel = new TextView(this);
        nameLabel.setText("Name other devices see");
        col.addView(nameLabel);
        nameField = new EditText(this);
        nameField.setText(prefs.getString("name", "S26"));
        nameField.setSingleLine(true);
        col.addView(nameField);

        toggle = new Button(this);
        toggle.setOnClickListener(v -> {
            if (RelayService.relay == null) {
                String team = teamField.getText().toString().trim();
                if (team.isEmpty()) {
                    teamField.setError("Enter the team key from Bondtun");
                    return;
                }
                prefs.edit().putString("team", team)
                        .putString("name", nameField.getText().toString().trim()).apply();
                startForegroundService(new Intent(this, RelayService.class));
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
        sb.append("Sharing: ").append(RelayService.status).append("\n");
        sb.append("Cellular line: ").append(RelayService.cell != null ? "connected" : "not available").append("\n");
        sb.append("Wi-Fi uplink:  ").append(RelayService.wifi != null ? "connected" : "not joined").append("\n");
        sb.append("This phone's addresses (if a device can't find it, add the hotspot one in Bondtun → Lines):\n");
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
