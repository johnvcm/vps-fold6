package net.mntlabs.paneloverlay;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.text.TextUtils;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

/**
 * Setup screen and automation entry point.
 *
 * From Termux:
 *   am start -n net.mntlabs.paneloverlay/.MainActivity \
 *       -a net.mntlabs.paneloverlay.action.START
 *   am start -n net.mntlabs.paneloverlay/.MainActivity \
 *       -a net.mntlabs.paneloverlay.action.STOP
 */
public class MainActivity extends Activity {
    public static final String ACTION_START = "net.mntlabs.paneloverlay.action.START";
    public static final String ACTION_STOP = "net.mntlabs.paneloverlay.action.STOP";
    public static final String EXTRA_URL = "url";

    private TextView status;
    private Button allowBtn;
    private Button startBtn;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (!handleAction(getIntent())) {
            buildUi();
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (!handleAction(intent) && status != null) {
            refresh();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (status != null) {
            refresh();
        }
    }

    /** Returns true when the intent was a START/STOP command and the activity can finish. */
    private boolean handleAction(Intent intent) {
        if (intent == null) {
            return false;
        }
        String action = intent.getAction();
        if (ACTION_STOP.equals(action)) {
            stopService(new Intent(this, OverlayService.class));
            finish();
            return true;
        }
        if (ACTION_START.equals(action)) {
            if (Settings.canDrawOverlays(this)) {
                Intent svc = new Intent(this, OverlayService.class).setAction(OverlayService.ACTION_START);
                String url = intent.getStringExtra(EXTRA_URL);
                if (!TextUtils.isEmpty(url)) {
                    svc.putExtra(EXTRA_URL, url);
                }
                if (Build.VERSION.SDK_INT >= 26) {
                    startForegroundService(svc);
                } else {
                    startService(svc);
                }
                finish();
                return true;
            }
            // No overlay permission yet: fall through to the setup screen.
            return false;
        }
        return false;
    }

    private int dp(int value) {
        return (int) (value * getResources().getDisplayMetrics().density + 0.5f);
    }

    private void buildUi() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(Color.BLACK);
        scroll.setFillViewport(true);

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(24), dp(40), dp(24), dp(24));
        scroll.addView(box);

        TextView eyebrow = new TextView(this);
        eyebrow.setText("FOLD DASHBOARD");
        eyebrow.setTextColor(Color.parseColor("#ffb454"));
        eyebrow.setTextSize(12);
        eyebrow.setLetterSpacing(0.18f);
        box.addView(eyebrow);

        TextView title = new TextView(this);
        title.setText("Panel Overlay");
        title.setTextColor(Color.parseColor("#f5efea"));
        title.setTextSize(30);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        box.addView(title);

        TextView desc = new TextView(this);
        desc.setText("Draws the local dashboard over Termux without taking focus, so Termux stays the focused app and Android keeps all 8 cores in the top-app cpuset. The overlay window keeps the screen awake.");
        desc.setTextColor(Color.parseColor("#9a909c"));
        desc.setTextSize(15);
        desc.setPadding(0, dp(10), 0, dp(24));
        box.addView(desc);

        status = new TextView(this);
        status.setTextSize(14);
        status.setPadding(0, 0, 0, dp(16));
        box.addView(status);

        allowBtn = makeButton("Allow display over other apps", false);
        allowBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                Intent i = new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:" + getPackageName()));
                startActivity(i);
            }
        });
        box.addView(allowBtn);

        startBtn = makeButton("Start overlay", true);
        startBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                Intent svc = new Intent(MainActivity.this, OverlayService.class)
                        .setAction(OverlayService.ACTION_START);
                if (Build.VERSION.SDK_INT >= 26) {
                    startForegroundService(svc);
                } else {
                    startService(svc);
                }
                refresh();
            }
        });
        box.addView(startBtn);

        Button stopBtn = makeButton("Stop overlay", false);
        stopBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                stopService(new Intent(MainActivity.this, OverlayService.class));
                refresh();
            }
        });
        box.addView(stopBtn);

        TextView tip = new TextView(this);
        tip.setText("From Termux:\n\nam start -n net.mntlabs.paneloverlay/.MainActivity -a net.mntlabs.paneloverlay.action.START\n\nam start -n net.mntlabs.paneloverlay/.MainActivity -a net.mntlabs.paneloverlay.action.STOP\n\nTo close the overlay, use the notification action or the STOP command above.");
        tip.setTextColor(Color.parseColor("#625969"));
        tip.setTextSize(12);
        tip.setTypeface(Typeface.MONOSPACE);
        tip.setPadding(0, dp(24), 0, 0);
        box.addView(tip);

        setContentView(scroll);
    }

    private Button makeButton(String label, boolean primary) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(16);
        if (primary) {
            b.setBackgroundColor(Color.parseColor("#ffb454"));
            b.setTextColor(Color.parseColor("#1a0f02"));
            b.setTypeface(Typeface.DEFAULT_BOLD);
        } else {
            b.setBackgroundColor(Color.parseColor("#1d1920"));
            b.setTextColor(Color.parseColor("#f5efea"));
        }
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, dp(52));
        lp.bottomMargin = dp(10);
        b.setLayoutParams(lp);
        return b;
    }

    private void refresh() {
        if (status == null) {
            return;
        }
        boolean allowed = Settings.canDrawOverlays(this);
        allowBtn.setVisibility(allowed ? View.GONE : View.VISIBLE);
        startBtn.setEnabled(allowed);
        startBtn.setAlpha(allowed ? 1f : 0.4f);
        boolean running = OverlayService.isRunning();
        if (!allowed) {
            status.setText("Missing permission: allow this app to display over other apps.");
            status.setTextColor(Color.parseColor("#ffb454"));
        } else if (running) {
            status.setText("Overlay active");
            status.setTextColor(Color.parseColor("#63d9a8"));
        } else {
            status.setText("Permission granted — ready to start.");
            status.setTextColor(Color.parseColor("#9a909c"));
        }
    }
}
