#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
SDK="${ANDROID_SDK_DIR:-${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/usr/local/lib/android/sdk}}}"
# Prefer an explicitly selected build-tools directory, otherwise choose the
# newest installed version.  This keeps the script usable on both local SDKs
# and GitHub-hosted runners without assuming a particular revision.
if [ -z "${ANDROID_BUILD_TOOLS:-}" ]; then
  BUILD_TOOLS=$(find "$SDK/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -n 1)
else
  BUILD_TOOLS="$ANDROID_BUILD_TOOLS"
fi
ANDROID_JAR="${ANDROID_JAR:-}"
if [ -z "$ANDROID_JAR" ]; then
  platform=$(find "$SDK/platforms" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -n 1)
  ANDROID_JAR="$platform/android.jar"
fi
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
OUT_APK="${1:-$SCRIPT_DIR/wgksu-status.apk}"
KEYSTORE="${APKSIGNER_KEYSTORE:-$WORK/wgksu-status.jks}"
STOREPASS="${APKSIGNER_KEYSTORE_PASSWORD:-wgksu-build-$(id -u)-$$}"

[ -x "$BUILD_TOOLS/aapt2" ] || { echo "ERROR: aapt2 not found in $BUILD_TOOLS" >&2; exit 1; }
[ -f "$ANDROID_JAR" ] || { echo "ERROR: android.jar not found at $ANDROID_JAR" >&2; exit 1; }

if [ -n "${APKSIGNER_KEYSTORE_BASE64:-}" ]; then
  [ -n "${APKSIGNER_KEYSTORE_PASSWORD:-}" ] || {
    echo "ERROR: APKSIGNER_KEYSTORE_PASSWORD is required with APKSIGNER_KEYSTORE_BASE64" >&2
    exit 1
  }
  KEYSTORE="$WORK/wgksu-release.jks"
  printf '%s' "$APKSIGNER_KEYSTORE_BASE64" | base64 -d > "$KEYSTORE"
elif [ ! -f "$KEYSTORE" ]; then
  # An APK signed with a temporary key can never be updated in place.
  if [ "${ALLOW_TEST_APK_SIGNING:-0}" != 1 ]; then
    echo "ERROR: set APKSIGNER_KEYSTORE_BASE64 (or APKSIGNER_KEYSTORE) and APKSIGNER_KEYSTORE_PASSWORD;" >&2
    echo "       use ALLOW_TEST_APK_SIGNING=1 only for test builds" >&2
    exit 1
  fi
  keytool -genkeypair -v \
    -keystore "$KEYSTORE" \
    -storepass "$STOREPASS" -keypass "$STOREPASS" \
    -alias wgksu \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=WireGuard-KSU, O=WireGuard-KSU, C=US" >/dev/null 2>&1
fi

mkdir -p "$WORK/res_flat" "$WORK/gen" "$WORK/classes" "$WORK/dex"

"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$WORK/res_flat/res.zip"
"$BUILD_TOOLS/aapt2" link \
  -I "$ANDROID_JAR" \
  --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  --java "$WORK/gen" \
  -o "$WORK/unaligned.apk" \
  "$WORK/res_flat/res.zip"

javac -source 8 -target 8 -bootclasspath "$ANDROID_JAR" -classpath "$ANDROID_JAR" \
  -d "$WORK/classes" \
  "$WORK/gen/io/github/pengdingkang/wgstatus/R.java" \
  "$SCRIPT_DIR/src/io/github/pengdingkang/wgstatus/"*.java

"$BUILD_TOOLS/d8" --min-api 28 --lib "$ANDROID_JAR" --output "$WORK/dex" \
  "$WORK/classes/io/github/pengdingkang/wgstatus/"*.class

(cd "$WORK/dex" && zip -q "$WORK/unaligned.apk" classes.dex)
"$BUILD_TOOLS/zipalign" -f -p 4 "$WORK/unaligned.apk" "$WORK/aligned.apk"
"$BUILD_TOOLS/apksigner" sign \
  --ks "$KEYSTORE" \
  --ks-key-alias wgksu \
  --ks-pass pass:"$STOREPASS" \
  --key-pass pass:"$STOREPASS" \
  --v1-signing-enabled true \
  --v2-signing-enabled true \
  --v3-signing-enabled true \
  --out "$OUT_APK" \
  "$WORK/aligned.apk"

"$BUILD_TOOLS/apksigner" verify --verbose "$OUT_APK"
ls -lh "$OUT_APK"
