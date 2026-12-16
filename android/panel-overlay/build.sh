#!/usr/bin/env bash
# Builds dist/panel-overlay.apk with the Android SDK command line tools only
# (aapt2 + javac + d8 + zipalign + apksigner), no Gradle required.
#
# Requirements:
#   ANDROID_HOME (or ANDROID_SDK_ROOT) pointing at an SDK with
#   platforms/android-36 and build-tools/37.0.0, plus a JDK (javac).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
API_LEVEL="${API_LEVEL:-36}"
BUILD_TOOLS="${BUILD_TOOLS:-37.0.0}"
ANDROID_JAR="$SDK/platforms/android-$API_LEVEL/android.jar"
BT="$SDK/build-tools/$BUILD_TOOLS"

[ -f "$ANDROID_JAR" ] || { echo "missing $ANDROID_JAR" >&2; exit 1; }
[ -x "$BT/aapt2" ] || { echo "missing $BT/aapt2" >&2; exit 1; }

BUILD="$HERE/build"
DIST="$HERE/dist"
rm -rf "$BUILD" "$DIST"
mkdir -p "$BUILD/gen" "$BUILD/classes" "$BUILD/dex" "$DIST"

echo "==> aapt2 compile/link"
"$BT/aapt2" compile --dir "$HERE/res" -o "$BUILD/res.zip"
"$BT/aapt2" link \
  -o "$BUILD/base.apk" \
  -I "$ANDROID_JAR" \
  --manifest "$HERE/AndroidManifest.xml" \
  --java "$BUILD/gen" \
  "$BUILD/res.zip"

echo "==> javac"
SOURCES=()
while IFS= read -r -d '' f; do SOURCES+=("$f"); done \
  < <(find "$HERE/java" "$BUILD/gen" -name '*.java' -print0)
javac -source 8 -target 8 -Xlint:-options \
  -bootclasspath "$ANDROID_JAR" \
  -d "$BUILD/classes" \
  "${SOURCES[@]}"

echo "==> d8"
CLASSES=()
while IFS= read -r -d '' f; do CLASSES+=("$f"); done \
  < <(find "$BUILD/classes" -name '*.class' -print0)
"$BT/d8" --release --min-api 26 --lib "$ANDROID_JAR" --output "$BUILD/dex" "${CLASSES[@]}"

echo "==> package + align + sign"
(cd "$BUILD/dex" && zip -q "$BUILD/base.apk" classes.dex)
"$BT/zipalign" -f 4 "$BUILD/base.apk" "$BUILD/aligned.apk"

KEYSTORE="${KEYSTORE:-$HOME/.android/debug.keystore}"
if [ ! -f "$KEYSTORE" ]; then
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -keystore "$KEYSTORE" -storepass android -keypass android \
    -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
fi
OUT="$DIST/panel-overlay.apk"
"$BT/apksigner" sign \
  --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
  --ks-key-alias androiddebugkey \
  --out "$OUT" "$BUILD/aligned.apk"
"$BT/apksigner" verify --print-certs "$OUT" | head -3
echo "==> $OUT"
ls -lh "$OUT"
