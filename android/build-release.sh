#!/bin/sh
# Build, unit-test, and sign the release Ferry Android APK into ../dist/.
set -eu
cd "$(dirname "$0")"

if [ -z "${JAVA_HOME:-}" ] && [ -d "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home" ]; then
  export JAVA_HOME="/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
fi
if [ -z "${ANDROID_HOME:-}" ]; then
  if [ -d "/opt/homebrew/share/android-commandlinetools" ]; then
    export ANDROID_HOME="/opt/homebrew/share/android-commandlinetools"
  elif [ -d "$HOME/Library/Android/sdk" ]; then
    export ANDROID_HOME="$HOME/Library/Android/sdk"
  fi
fi

KEYSTORE_DIR="$HOME/.config/xorvo-apps"
KEYSTORE_ENV="$KEYSTORE_DIR/ferry-android.env"
KEYSTORE_FILE="$KEYSTORE_DIR/ferry-android.jks"
mkdir -p "$KEYSTORE_DIR"
chmod 700 "$KEYSTORE_DIR"

if [ ! -f "$KEYSTORE_FILE" ] || [ ! -f "$KEYSTORE_ENV" ]; then
  PASS="$(openssl rand -hex 24)"
  "$JAVA_HOME/bin/keytool" -genkeypair -v \
    -keystore "$KEYSTORE_FILE" \
    -keyalg RSA -keysize 4096 -validity 10000 \
    -alias ferry \
    -storepass "$PASS" -keypass "$PASS" \
    -dname "CN=Ferry Android, O=Xorvo, C=US" >/dev/null 2>&1
  chmod 600 "$KEYSTORE_FILE"
  cat > "$KEYSTORE_ENV" <<EOF
FERRY_KEYSTORE_PATH="$KEYSTORE_FILE"
FERRY_KEYSTORE_PASSWORD="$PASS"
FERRY_KEY_ALIAS="ferry"
FERRY_KEY_PASSWORD="$PASS"
EOF
  chmod 600 "$KEYSTORE_ENV"
  echo "Created persistent release keystore at $KEYSTORE_FILE"
fi

# shellcheck disable=SC1090
. "$KEYSTORE_ENV"
export FERRY_KEYSTORE_PATH FERRY_KEYSTORE_PASSWORD FERRY_KEY_ALIAS FERRY_KEY_PASSWORD

VERSION_NAME="${FERRY_VERSION_NAME:-0.3.0}"
VERSION_CODE="${FERRY_VERSION_CODE:-10}"
export FERRY_VERSION_NAME="$VERSION_NAME"
export FERRY_VERSION_CODE="$VERSION_CODE"

./gradlew --no-daemon testDebugUnitTest assembleRelease

APK_SRC="app/build/outputs/apk/release/app-release.apk"
[ -f "$APK_SRC" ] || { echo "Missing release APK at $APK_SRC" >&2; exit 1; }

OUT_DIR="../dist"
mkdir -p "$OUT_DIR"
OUT_APK="$OUT_DIR/ferry-android-v${VERSION_NAME}.apk"
cp "$APK_SRC" "$OUT_APK"
(cd "$OUT_DIR" && shasum -a 256 "ferry-android-v${VERSION_NAME}.apk" > SHA256SUMS.txt)
echo "Built & signed: $OUT_APK"
cat "$OUT_DIR/SHA256SUMS.txt"
