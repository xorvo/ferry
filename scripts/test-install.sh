#!/bin/sh
# Exercise the packaged installer without registering services with the host.
# A tiny supervisor shim starts the real expiry worker in a disposable HOME.
set -eu
cd "$(dirname "$0")/.."
HOME=$(mktemp -d)
export HOME
cleanup() {
  if [ -s "$HOME/worker.pid" ]; then kill "$(cat "$HOME/worker.pid")" 2>/dev/null || true; fi
  rm -rf -- "$HOME"
}
trap cleanup EXIT
tar -xzf dist/*.tar.gz -C "$HOME"
installer="$HOME/ferry-$(uname -s)-$(uname -m)/install.sh"
"$installer" --no-service
app="$HOME/.local/bin/ferry"
"$app" status | grep -F 'copies · disabled'
"$app" devices
mkdir "$HOME/shims"
export PATH="$HOME/shims:$PATH"
cat > "$HOME/shims/supervise" <<'SH'
#!/bin/sh
set -eu
case "$*" in
  '--user show-environment'|'--user daemon-reload'|'--user enable ferry-expiry.service'|bootout*) exit 0 ;;
  '--user restart ferry-expiry.service')
    grep -Fq 'ExecStart="%h/.local/bin/ferry" maintain' "$HOME/.config/systemd/user/ferry-expiry.service" ;;
  bootstrap*)
    grep -Fq 'exec "$HOME/.local/bin/ferry" maintain' "$3" ;;
  *) echo "Unexpected service command: $*" >&2; exit 1 ;;
esac
"$HOME/.local/bin/ferry" maintain </dev/null >"$HOME/worker.log" 2>&1 &
echo "$!" >"$HOME/worker.pid"
SH
chmod +x "$HOME/shims/supervise"
ln -s supervise "$HOME/shims/systemctl"
ln -s supervise "$HOME/shims/launchctl"
"$installer"
"$app" status | grep -F 'copies · enabled'
