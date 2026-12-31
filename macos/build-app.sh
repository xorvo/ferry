#!/bin/sh
# Build the native macOS Menu Bar app (Ferry.app) and optionally install to ~/Applications.
set -eu
cd "$(dirname "$0")"

swift build -c release
BIN=".build/release/FerryBar"
[ -x "$BIN" ] || { echo "Build failed: missing $BIN" >&2; exit 1; }

OUT_APP="../dist/Ferry.app"
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"
cp "$BIN" "$OUT_APP/Contents/MacOS/FerryBar"
chmod 755 "$OUT_APP/Contents/MacOS/FerryBar"

cat > "$OUT_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Ferry</string>
  <key>CFBundleExecutable</key>
  <string>FerryBar</string>
  <key>CFBundleIdentifier</key>
  <string>com.xorvo.ferry.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Ferry</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

if [ "${1:-}" = "--install" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Ferry.app"
  cp -R "$OUT_APP" "$HOME/Applications/Ferry.app"
  echo "Installed $HOME/Applications/Ferry.app"
else
  echo "Built $OUT_APP"
fi
