#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
platform=$(uname -s)-$(uname -m)
dir=dist/ferry-$platform
rm -rf "$dir"
mkdir -p "$dir"
cp target/release/ferry install.sh README.md "$dir/"
mkdir -p "$dir/docs"
cp docs/protocol-v2.md "$dir/docs/"
if [ -d docs/screenshots ] && ls docs/screenshots/*.png >/dev/null 2>&1; then
  mkdir -p "$dir/docs/screenshots"
  cp docs/screenshots/*.png "$dir/docs/screenshots/"
fi
if [ "$(uname -s)" = "Darwin" ] && command -v swift >/dev/null 2>&1; then
  ./macos/build-app.sh
  if [ -d dist/Ferry.app ]; then
    cp -R dist/Ferry.app "$dir/Ferry.app"
  fi
fi
chmod 755 "$dir"/ferry "$dir"/install.sh
tar -C dist -czf "$dir.tar.gz" "ferry-$platform"
