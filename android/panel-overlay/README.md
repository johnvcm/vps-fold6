# Panel Overlay

Small Android app (`net.mntlabs.paneloverlay`) that draws the Fold Dashboard
(`http://127.0.0.1:8080/__vps/panel/`) over other apps without taking focus.
Because the overlay window is `FLAG_NOT_FOCUSABLE`, Termux stays the focused
app and Android keeps the whole UID on the `top-app` cpuset (all 8 cores).

## How it works

- `OverlayService` is a foreground service that adds a full-screen
  `TYPE_APPLICATION_OVERLAY` window with `FLAG_NOT_FOCUSABLE |
  FLAG_NOT_TOUCH_MODAL | FLAG_LAYOUT_IN_SCREEN | FLAG_LAYOUT_NO_LIMITS |
  FLAG_KEEP_SCREEN_ON` and a WebView pointing at the loopback dashboard.
  After each load it injects JS to hide the page's tap-to-start intro and
  fullscreen button and to provide a no-op wake lock, so the footer reports
  `screen awake`. A load error schedules a reload after 3 s. The notification
  carries a **Stop panel** action.
- `MainActivity` is the setup screen (permission, start, stop) and the
  automation entry point used by `vpsctl panel overlay start|stop`:
  `net.mntlabs.paneloverlay.action.START` / `.STOP`.
- `targetSdk 28` / `minSdk 26`: a foreground service needs no type declaration
  and loopback HTTP is allowed via `usesCleartextTraffic="true"`.
- Window insets keep content clear of the navigation bar and side cutouts; the
  page itself reserves the top cutout strip.

## Build

No Gradle; only the Android SDK command line tools and a JDK:

```bash
./build.sh
# -> dist/panel-overlay.apk (signed with ~/.android/debug.keystore unless KEYSTORE=...)
```

Requirements: `ANDROID_HOME` (default `~/Library/Android/sdk`) with
`platforms/android-36` and `build-tools/37.0.0` (override with `API_LEVEL` /
`BUILD_TOOLS`), plus `javac`, `keytool` and `zip`.

## Install on the Fold

Copy the APK to `~/vps/panel/panel-overlay.apk` on the Fold, then from Termux:

```bash
vpsctl panel overlay install    # opens the package installer
vpsctl panel overlay start
vpsctl panel overlay status     # or stop
```

The first install and the **display over other apps** permission require
touch on the device (or `adb install` plus
`adb shell appops set net.mntlabs.paneloverlay SYSTEM_ALERT_WINDOW allow`).

## Fullscreen without the Android status bar

`TYPE_APPLICATION_OVERLAY` windows sit below the system status bar, so an
overlay cannot hide it by itself. Hide the system bars while Termux (the
focused app underneath) is in front:

```bash
adb shell settings put global policy_control immersive.full=com.termux
# undo: adb shell settings delete global policy_control
```

The setting persists across reboots and only applies while `com.termux` is the
focused app; swiping from the edge shows the bars temporarily.
