# Ferry

Cross-platform AirDrop replacement for your own **macOS, Linux, and (soon) iOS** devices over **LAN** and **Tailscale** — no SSH setup, no cloud relay, no approval dialogs between your own devices.

```sh
ferry send photo.jpg                       # interactive picker (auto-discovered peers)
ferry send ./Trip --to home                # send a folder tree
ferry send notes.pdf --to home --folder Work
ferry send scan.pdf --to home --temp 1h    # auto-expiring temporary drop
ferry send --text "https://example.com"    # beam a URL or snippet
ferry clip                                 # send your current clipboard
```

Ferry runs a single lightweight background daemon (`ferry daemon`) on each computer that advertises `_ferry._tcp` over mDNS on your LAN, listens over TLS 1.3 on port `7337`, and sweeps expired temporary files. Over Tailscale, Ferry automatically discovers online peers and caches fleet endpoints so transfers keep working across subnets.

See [docs/protocol-v2.md](docs/protocol-v2.md) for the exact HTTPS/TLS + CryptoKit-compatible wire protocol shared by desktop and iOS.

---

## Install

Download your release archive, verify its checksum, and run `./install.sh` as your normal user:

```sh
cargo build --release --locked
./install.sh
export PATH="$HOME/.local/bin:$PATH"
ferry doctor
```

The installer puts `ferry` in `~/.local/bin/ferry` and starts `ferry daemon` via `systemd --user` on Linux or a `LaunchAgent` on macOS (automatically cleaning up any legacy v0.1 `ferry-expiry` service). Use `./install.sh --no-service` to install only the binary.

> **Linux firewall note:** If `ufw` or `firewalld` is active on a Linux receiver, allow TCP port `7337` (and UDP `5353` for mDNS): `sudo ufw allow 7337/tcp`.

---

## Set up your personal fleet (once per device)

Your own devices share a single 32-byte **Fleet Key**. Any device in your fleet automatically discovers, mutually authenticates, and auto-accepts transfers from every other device in your fleet — no N×N pairing.

1. On your first computer:
   ```sh
   ferry init
   ```
   This generates your Fleet Key and prints both a terminal QR code and a `ferry://join?v=2&k=...` token.

2. On every other computer (two ways):
   - **Token / QR:**
     ```sh
     ferry join 'ferry://join?v=2&k=...'
     ```
   - **6-digit LAN PIN (no copy-paste needed):**
     Run `ferry invite` on an existing fleet device, then run `ferry join` on the new device and type the 6-digit PIN.

3. Check discovered devices:
   ```sh
   ferry devices
   ferry doctor
   ```

---

## Sending files, folders, and text

- **Interactive picker:** Run `ferry send FILE...` (or a folder, or `ferry clip`). Press `1`–`9` to send immediately, `↑↓` / `jk` to move, `→` to override the destination folder or temporary timer for this send, `←` to go back, `q` to cancel.
- **Direct send:** Pass `--to <device-name>` (or device ID prefix, or `host:port`).
- **Text & clipboard:**
  - `ferry send --text "hello"`
  - `echo "hello" | ferry send - --to home`
  - `ferry clip --to asus`
  - On desktop GUI sessions, received text is copied to the clipboard and triggers a desktop notification (never auto-opening URLs). Pass `--save` to also write a `Note-*.txt` file; headless servers automatically save received text to `Inbox`.

### Destinations & Temporary copies

| Receiver command | Result |
| --- | --- |
| `ferry status` | Show identity, fleet ID, daemon state, policy, and approved folders |
| `ferry allow Work "$HOME/Documents/Work"` | Approve an existing folder under the name `Work` |
| `ferry disallow Work` | Stop accepting deliveries to `Work` (keeps existing files) |
| `ferry policy fleet-only \| open \| ask` | Control who can send to this computer (default: `fleet-only`) |
| `ferry rename studio` | Change this computer's advertised display name |
| `ferry block <device-id>` / `ferry unblock <device-id>` | Block or unblock a specific device ID |
| `ferry set-default home --folder Work` | Set your default destination when sending to `home` |
| `ferry clean` | Process due temporary files immediately |
| `ferry doctor` | Check daemon, LAN IPs, mDNS, Tailscale, peers, and clipboard |

- **Default Inbox:** `~/Ferry/Inbox` (avoids macOS Downloads privacy prompts under LaunchAgent).
- **Duplicate protection:** Existing files and folders are **never overwritten**. Duplicate names automatically save as `photo (2).jpg` or `Trip (2)/`.
- **Temporary files (`15m`, `1h`, `24h`):** Land in `~/Ferry/Temporary` with inode/mtime-checked lease records in `~/.config/ferry/leases/`. Move or edit a file to keep it permanently.

---

## Desktop shortcuts

For Finder (macOS), create a Quick Action receiving files/folders, add **Run Shell Script** (pass input **as arguments**), and run:

```sh
"$HOME/.local/bin/ferry" send --to home -- "$@"
```

The same command works in Thunar custom actions (`%F`) or Nautilus scripts on Linux.

---

## Development

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --locked --release
./scripts/package.sh
./scripts/test-install.sh
```
