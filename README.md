# Ferry

Send a file to one of your own computers over SSH, on a LAN or through Tailscale. Pick the computer with a number key. Use **→** to change the destination for one send. The receiver saves the file without an approval dialog.

```sh
ferry send photo.jpg
ferry send photo.jpg --to home
ferry send notes.pdf --to home --folder Work
ferry send scan.pdf --to home --temp 1h
```

Ferry runs on **Linux and macOS**. It uses the SSH host names and credentials you already trust. It does not need a cloud account, relay, or additional listening port. Each sender keeps its own list of devices. Automatic cluster enrollment, phone clients, Windows, folder transfers, and offline queues are outside this release.

## Install on both computers

Download your build from [Releases](https://github.com/xorvo/ferry/releases). Extract the archive and run `./install.sh` inside it as your normal user. For a private repo, sign in with the GitHub CLI on the computer doing the download. You can also move the archive to another computer yourself. The installed app never uses GitHub credentials.

To download and verify the matching release in a new temporary directory, run

```sh
(
  set -eu
  cd "$(mktemp -d)"
  pkg="ferry-$(uname -s)-$(uname -m).tar.gz"
  gh release download v0.1.0 -R xorvo/ferry -p "$pkg" -p SHA256SUMS
  grep -F "  $pkg" SHA256SUMS > check
  if command -v sha256sum >/dev/null; then sha256sum -c check; else shasum -a 256 -c check; fi
  tar -xzf "$pkg"
  "./${pkg%.tar.gz}/install.sh"
)
export PATH="$HOME/.local/bin:$PATH"
ferry status
```

Install into `~/.local/bin` on each computer. Add that directory to your shell's PATH if necessary. To build from source, use a current stable Rust toolchain and run `cargo build --release --locked` followed by `./install.sh` in the checkout. OpenSSH must be installed. No root privileges are needed for Ferry.

By default the installer enables a per-user expiry worker using systemd on Linux or a LaunchAgent on macOS. Run the installer from a logged-in desktop session on macOS. For permanent files only, use `./install.sh --no-service`. That option leaves any existing service alone. On a machine without a user service manager, supervise `~/.local/bin/ferry maintain` yourself for temporary copies. An inactive worker disables new temporary sends.

## Pair once per sender

1. On the receiving computer, enable your normal SSH server (Remote Login on macOS). Only expose it to networks and accounts you trust. Choose an address reachable from the sender, such as a Tailscale name, LAN address, or SSH config alias.
2. On the sender, connect with `ssh user@hostname` and verify the server's key fingerprint through a trusted channel. Confirm that `ssh -oBatchMode=yes user@hostname true` works without prompting. Ferry never accepts unknown host keys, installs SSH credentials, or forwards an SSH agent.
3. On the sender, save a short name and send a small file.

```sh
ferry pair home user@hostname
ferry devices --check
ferry send --to home -- ./photo.jpg
```

Use `ferry pair home home-server` if you already have an SSH alias named `home-server`. Pair in the other direction if both devices should send. Run `ferry forget home` to remove the shortcut. Revoke actual access through SSH. Anyone already allowed a shell on the account has that account's normal permissions. For a dedicated SSH key, you can restrict its authorized_keys entry to the absolute Ferry receiver command (for example `restrict,command="/home/alex/.local/bin/ferry receive"` before the public key). A restricted key must be tested with `ferry pair`, since it cannot run `true`.

## Choose where it lands

| On the receiver | Result |
| --- | --- |
| `ferry status` | List approved folders and check expiry availability |
| `ferry allow Work "$HOME/Documents/Work"` | Approve an existing folder under the name Work |
| `ferry disallow Work` | Block new deliveries to Work and keep existing files |
| `ferry clean` | Process due temporary files immediately |

The default **Inbox** is `~/Ferry/Inbox`. Only approve ordinary data folders. Avoid shell startup, application, executable and configuration directories. macOS privacy settings can restrict access to Documents, Downloads or Desktop for SSH processes. Use Inbox when in doubt.

Run `ferry pair home user@hostname --folder Work` on the sender to refresh the list and make Work the default. Pair with `--temp 1h` for a temporary default or with neither option to reset to Inbox. Pair again after changing receiver options. A send always rechecks the receiver's rules. `ferry devices` shows the saved list without waiting for the network.

For the picker, run `ferry send FILE...`. Press a number to send immediately, or use **↑ ↓** and **Enter**. **→** opens folders and timers. **←** returns. **q** cancels. Use `--dry-run` to validate local files and cached choices without connecting. Use `--` before paths that start with a dash.

### Temporary files

Choose `15m`, `1h`, or `24h`. The receiver starts the clock at delivery and puts the file in `~/Ferry/Temporary`. The worker checks every 30 seconds and at startup. If the machine is sleeping, logged out or the service has stopped, cleanup waits until the worker runs again. Move a file out to keep it. The worker skips changed file identities, sizes and modification times. Expiry is housekeeping, not secure erasure. Copies, backups and open file handles can outlive the timer.

### Delivery guarantees

- Each transfer uses one authenticated SSH session. File names and destinations travel as data. Only the fixed receiver command runs on the remote shell.
- Send up to 128 regular files at a time, up to 1 GiB each. Names must be visible UTF-8 basenames without path separators or control characters. Links and directories are rejected. Contents only are copied, with owner-only permissions. Use a filesystem supporting hard links.
- The receiver stages in the destination directory, verifies the exact length and SHA-256, syncs, then links into place without overwriting. An existing name fails, including simultaneous sends. Rename or choose another folder to retry.
- A verified receipt confirms each file separately. Batches stop on error and earlier deliveries remain. A disconnected session can lose the receipt after the file landed. Check before retrying. The sender gives each file up to 15 minutes of network time. Interrupted transfers normally discard staging files. A forced process kill or power loss can leave a hidden `.ferry-*` partial file for manual review.
- No offline queue, automatic retry, auto-open, or execution of received files. For a missing device, check SSH first, then `ferry devices --check` and `ferry status` on the receiver.

## Desktop shortcuts

For direct sends, use your file manager's custom action for the paired name. In Thunar, set the command to `/absolute/path/to/ferry send --to home -- %F` and enable regular file types. For Finder, create a Quick Action that receives files, add **Run Shell Script**, select **as arguments**, and use the command below. The same script works as a Nautilus script. Choose one saved destination per action.

```sh
"$HOME/.local/bin/ferry" send --to home -- "$@"
```

## Upgrade or remove

Re-run the installer to upgrade. To stop the expiry worker, use `systemctl --user disable --now ferry-expiry.service` on Linux, or `launchctl bootout "gui/$(id -u)/io.github.xorvo.ferry.expiry"` on macOS. Delete only the corresponding unit at `~/.config/systemd/user/ferry-expiry.service` or `~/Library/LaunchAgents/io.github.xorvo.ferry.expiry.plist` and the executable at `~/.local/bin/ferry`. Pairings and expiration records live in `~/.config/ferry`. Review temporary files before removing the worker. Existing files remain.

## Development

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --locked --release
./scripts/package.sh
```

The integration tests run isolated sender and receiver processes with a local SSH substitute. They do not contact your devices. The package workflow builds native archives on Linux x86-64 and ARM64 and on Intel and Apple silicon Macs.
