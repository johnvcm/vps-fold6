package net.mntlabs.paneloverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.PixelFormat;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.Toast;

/**
 * Foreground service that shows the Fold Dashboard in a non-focusable
 * TYPE_APPLICATION_OVERLAY window. Because the window is FLAG_NOT_FOCUSABLE,
 * input focus (and the top-app cpuset) stays with the app underneath, i.e.
 * Termux.
 */
public class OverlayService extends Service {
    public static final String ACTION_START = "net.mntlabs.paneloverlay.service.START";
    public static final String ACTION_STOP = "net.mntlabs.paneloverlay.service.STOP";
    public static final String EXTRA_URL = "url";

    private static final String TAG = "PanelOverlay";
    private static final String CHANNEL_ID = "panel";
    private static final int NOTIFICATION_ID = 1;
    private static final String DEFAULT_URL = "http://127.0.0.1:8080/__vps/panel/";

    /**
     * Runs after each page load. The dashboard was written for a browser tab:
     * it shows a "tap to start" intro, asks for the Fullscreen API and takes a
     * screen wake lock. Inside the overlay the window itself keeps the screen
     * awake (FLAG_KEEP_SCREEN_ON) and is already full screen, so we dismiss the
     * intro and provide a no-op wake lock so the footer reports "screen awake".
     */
    private static final String INJECT_JS =
            "(function(){"
            + "try{"
            + "if(!navigator.wakeLock){Object.defineProperty(navigator,'wakeLock',{configurable:true,value:{"
            + "request:function(){return Promise.resolve({released:false,addEventListener:function(){},removeEventListener:function(){},release:function(){return Promise.resolve();}});}"
            + "}});}"
            + "}catch(e){}"
            + "try{localStorage.setItem('fold-panel-awake','1');}catch(e){}"
            + "var i=document.getElementById('intro');if(i){i.classList.add('some');i.style.display='none';}"
            + "var b=document.getElementById('fullscreenBtn');if(b){b.style.display='none';}"
            + "var d=document.getElementById('screenDot');if(d){d.className='dot ok';}"
            + "var s=document.getElementById('screenState');if(s){s.textContent='screen awake';}"
            + "})();";

    private static volatile boolean running = false;

    private WindowManager wm;
    private FrameLayout root;
    private WebView web;
    private String url = DEFAULT_URL;
    private final Handler handler = new Handler(Looper.getMainLooper());

    public static boolean isRunning() {
        return running;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        wm = (WindowManager) getSystemService(WINDOW_SERVICE);
        createChannel();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || ACTION_STOP.equals(intent.getAction())) {
            stopSelf();
            return START_NOT_STICKY;
        }
        startForeground(NOTIFICATION_ID, buildNotification());
        if (!Settings.canDrawOverlays(this)) {
            Toast.makeText(this, "Allow display over other apps first", Toast.LENGTH_LONG).show();
            stopSelf();
            return START_NOT_STICKY;
        }
        String extraUrl = intent.getStringExtra(EXTRA_URL);
        if (extraUrl != null && !extraUrl.isEmpty()) {
            url = extraUrl;
        }
        showOverlay();
        return START_NOT_STICKY;
    }

    private void createChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
            NotificationChannel channel = new NotificationChannel(
                    CHANNEL_ID, "Panel overlay", NotificationManager.IMPORTANCE_LOW);
            channel.setDescription("Keeps the Fold Dashboard overlay running");
            channel.setShowBadge(false);
            nm.createNotificationChannel(channel);
        }
    }

    private Notification buildNotification() {
        Intent open = new Intent(this, MainActivity.class);
        PendingIntent pendingOpen = PendingIntent.getActivity(this, 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Intent stop = new Intent(this, OverlayService.class).setAction(ACTION_STOP);
        PendingIntent pendingStop = PendingIntent.getService(this, 1, stop,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder builder = Build.VERSION.SDK_INT >= 26
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        builder.setSmallIcon(R.drawable.ic_stat_panel)
                .setContentTitle("Fold Dashboard")
                .setContentText("Panel overlay active")
                .setContentIntent(pendingOpen)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(
                        android.R.drawable.ic_menu_close_clear_cancel, "Stop panel", pendingStop).build());
        return builder.build();
    }

    private void showOverlay() {
        if (root != null) {
            if (web != null && !url.equals(web.getUrl())) {
                web.loadUrl(url);
            }
            return;
        }
        final FrameLayout container = new FrameLayout(this);
        container.setBackgroundColor(Color.BLACK);

        WebView view = new WebView(this);
        WebSettings s = view.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);
        s.setCacheMode(WebSettings.LOAD_DEFAULT);
        view.setBackgroundColor(Color.BLACK);
        view.setVerticalScrollBarEnabled(false);
        view.setHorizontalScrollBarEnabled(false);
        view.setOverScrollMode(View.OVER_SCROLL_NEVER);
        view.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageFinished(WebView v, String u) {
                v.evaluateJavascript(INJECT_JS, null);
            }

            @Override
            public void onReceivedError(WebView v, WebResourceRequest request, WebResourceError error) {
                if (request != null && request.isForMainFrame()) {
                    Log.w(TAG, "page load error: " + error.getDescription());
                    handler.postDelayed(new Runnable() {
                        @Override
                        public void run() {
                            if (web != null) {
                                web.reload();
                            }
                        }
                    }, 3000);
                }
            }
        });
        container.addView(view, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        // Keep the content clear of the navigation bar and side cutouts; the
        // top is left to the page, which already reserves the camera cutout and
        // status bar strip on the Fold cover screen.
        container.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
            @Override
            public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
                int left;
                int right;
                int bottom;
                if (Build.VERSION.SDK_INT >= 30) {
                    Insets bars = insets.getInsets(
                            WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                    left = bars.left;
                    right = bars.right;
                    bottom = bars.bottom;
                } else {
                    left = insets.getSystemWindowInsetLeft();
                    right = insets.getSystemWindowInsetRight();
                    bottom = insets.getSystemWindowInsetBottom();
                }
                v.setPadding(left, 0, right, bottom);
                return insets;
            }
        });

        int type = Build.VERSION.SDK_INT >= 26
                ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                : WindowManager.LayoutParams.TYPE_PHONE;
        WindowManager.LayoutParams params = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.MATCH_PARENT,
                type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                        | WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                PixelFormat.TRANSLUCENT);
        params.gravity = Gravity.TOP | Gravity.START;
        if (Build.VERSION.SDK_INT >= 30) {
            params.layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        } else if (Build.VERSION.SDK_INT >= 28) {
            params.layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
        }
        params.setTitle("Fold Panel");

        try {
            wm.addView(container, params);
        } catch (Exception e) {
            Log.e(TAG, "addView failed", e);
            Toast.makeText(this, "Could not show overlay: " + e.getMessage(), Toast.LENGTH_LONG).show();
            view.destroy();
            stopSelf();
            return;
        }
        root = container;
        web = view;
        running = true;
        view.loadUrl(url);
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        if (root != null) {
            root.requestLayout();
        }
    }

    @Override
    public void onDestroy() {
        running = false;
        handler.removeCallbacksAndMessages(null);
        if (root != null) {
            try {
                wm.removeView(root);
            } catch (Exception ignored) {
                // already detached
            }
        }
        if (web != null) {
            web.destroy();
        }
        root = null;
        web = null;
        super.onDestroy();
    }
}
