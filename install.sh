#!/bin/sh
# Install Ferry from a release archive or a built checkout.
set -eu
umask 077
cd "$(dirname "$0")"
case "$#" in
  0) service=1 ;;
  1) if [ "$1" = --no-service ]; then service=0; else echo "Usage: ./install.sh [--no-service]" >&2; exit 2; fi ;;
  *) echo "Usage: ./install.sh [--no-service]" >&2; exit 2 ;;
esac
case "$(uname -s)" in Linux|Darwin) ;; *) echo 'Ferry requires Linux or macOS' >&2; exit 1 ;; esac
src=./ferry
if [ ! -x "$src" ]; then src=./target/release/ferry; fi
[ -x "$src" ] || { echo 'Run cargo build --release --locked first' >&2; exit 1; }
bin="$HOME/.local/bin"
mkdir -p "$bin"
stage=$(mktemp "$bin/.ferry-install.XXXXXXXX")
trap 'if [ -f "$stage" ]; then unlink "$stage"; fi' EXIT
cp "$src" "$stage"
chmod 700 "$stage"
"$stage" --version
if [ -e "$bin/ferry" ] || [ -L "$bin/ferry" ]; then
  if [ ! -f "$bin/ferry" ] || [ -L "$bin/ferry" ] || ! "$bin/ferry" --help 2>/dev/null | grep -qE 'ferry (pair home|init)'; then
    echo "Refusing to replace an unrelated $bin/ferry" >&2
    exit 1
  fi
fi
mv -f "$stage" "$bin/ferry"
echo "Installed $bin/ferry"
if [ "$(uname -s)" = "Darwin" ] && [ -d "./Ferry.app" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Ferry.app"
  cp -R "./Ferry.app" "$HOME/Applications/Ferry.app"
  echo "Installed $HOME/Applications/Ferry.app"
  if [ "$service" = 1 ] && pgrep -f "$HOME/Applications/Ferry.app/Contents/MacOS/FerryBar" >/dev/null 2>&1; then
    pkill -f "$HOME/Applications/Ferry.app/Contents/MacOS/FerryBar" 2>/dev/null || true
    sleep 0.3
    open "$HOME/Applications/Ferry.app" 2>/dev/null || true
  fi
fi
case ":$PATH:" in *":$bin:"*) ;; *) echo 'Add ~/.local/bin to PATH or run ~/.local/bin/ferry directly.' ;; esac
if [ "$service" = 0 ]; then exit 0; fi
case "$(uname -s)" in
  Linux)
    if ! command -v systemctl >/dev/null || ! systemctl --user show-environment >/dev/null 2>&1; then
      echo 'No user systemd session. Run ferry daemon under your supervisor to enable receiving and expiry.' >&2
      exit 0
    fi
    dir="$HOME/.config/systemd/user"
    mkdir -p "$dir"
    # Clean up legacy v0.1 expiry-only unit if present
    if [ -f "$dir/ferry-expiry.service" ]; then
      systemctl --user disable --now ferry-expiry.service 2>/dev/null || true
      rm -f "$dir/ferry-expiry.service"
    fi
    cat > "$dir/ferry-daemon.service" <<'UNIT'
[Unit]
Description=Ferry local network receiver, discovery, and expiry daemon
After=network-online.target

[Service]
ExecStart="%h/.local/bin/ferry" daemon
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=default.target
UNIT
    systemctl --user daemon-reload
    systemctl --user enable ferry-daemon.service
    systemctl --user restart ferry-daemon.service
    ;;
  Darwin)
    dir="$HOME/Library/LaunchAgents"
    mkdir -p "$dir"
    domain="gui/$(id -u)"
    # Clean up legacy v0.1 expiry-only LaunchAgent if present
    legacy="$dir/io.github.xorvo.ferry.expiry.plist"
    if [ -f "$legacy" ]; then
      launchctl bootout "$domain/io.github.xorvo.ferry.expiry" 2>/dev/null || true
      rm -f "$legacy"
    fi
    plist="$dir/io.github.xorvo.ferry.daemon.plist"
    cat > "$plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>io.github.xorvo.ferry.daemon</string>
<key>ProgramArguments</key><array><string>/bin/sh</string><string>-c</string><string>exec "$HOME/.local/bin/ferry" daemon</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>5</integer>
<key>Umask</key><integer>63</integer>
</dict></plist>
PLIST
    plutil -lint "$plist"
    launchctl bootout "$domain/io.github.xorvo.ferry.daemon" 2>/dev/null || true
    launchctl bootstrap "$domain" "$plist"
    ;;
esac
for n in 1 2 3 4 5; do
  if "$bin/ferry" status | grep -q 'Daemon · running'; then echo 'Ferry daemon running'; exit 0; fi
  sleep 1
done
echo 'Ferry installed, daemon did not start. Check ferry doctor.' >&2
exit 1
