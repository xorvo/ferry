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

# Build AppIcon.icns from the shared 1024x1024 Ferry icon so notifications & Finder show Ferry's icon.
ICON_SRC="../ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
if [ -f "$ICON_SRC" ] && command -v iconutil >/dev/null 2>&1 && command -v sips >/dev/null 2>&1; then
  ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"
  sips -z 16 16     "$ICON_SRC" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
  sips -z 32 32     "$ICON_SRC" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     "$ICON_SRC" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
  sips -z 64 64     "$ICON_SRC" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   "$ICON_SRC" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
  sips -z 256 256   "$ICON_SRC" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$ICON_SRC" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
  sips -z 512 512   "$ICON_SRC" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$ICON_SRC" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
  cp "$ICON_SRC" "$ICONSET_DIR/icon_512x512@2x.png"
  iconutil -c icns "$ICONSET_DIR" -o "$OUT_APP/Contents/Resources/AppIcon.icns"
  rm -rf "$(dirname "$ICONSET_DIR")"
fi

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
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.xorvo.ferry.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Ferry</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.3.1</string>
  <key>CFBundleVersion</key>
  <string>8</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

# Prefer a real Apple Development certificate so macOS Notification Center remembers
# authorization across rebuilds; fall back to ad-hoc signing if none is installed.
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n1 || true)"
if [ -n "$SIGN_ID" ]; then
  codesign --force --deep --sign "$SIGN_ID" "$OUT_APP" >/dev/null 2>&1 || codesign --force --deep --sign - "$OUT_APP" >/dev/null 2>&1 || true
else
  codesign --force --deep --sign - "$OUT_APP" >/dev/null 2>&1 || true
fi

if [ "${1:-}" = "--install" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Ferry.app"
  cp -R "$OUT_APP" "$HOME/Applications/Ferry.app"
  echo "Installed $HOME/Applications/Ferry.app"
else
  echo "Built $OUT_APP"
fi
