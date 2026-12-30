#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
platform=$(uname -s)-$(uname -m)
dir=dist/ferry-$platform
mkdir -p "$dir"
cp target/release/ferry install.sh README.md "$dir/"
chmod 755 "$dir"/ferry "$dir"/install.sh
tar -C dist -czf "$dir.tar.gz" "ferry-$platform"
