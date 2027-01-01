# Ferry — Agent & Engineering Guide

Ferry is a cross-platform local-network and Tailscale AirDrop replacement across **macOS, Linux, iOS, and Android**, sharing the Ferry v0.2 HTTPS/TLS 1.3 protocol ([docs/protocol-v2.md](docs/protocol-v2.md)).

## Cross-Platform Feature Parity Rule (Mandatory)

**Always keep all four platforms up to date in terms of features and protocol behavior:**
- **Rust daemon & CLI (`src/`)** — macOS & Linux
- **macOS Menu Bar app (`macos/Sources/FerryBar/`)** — `Ferry.app`
- **iOS app & Share Extension (`ios/`)** — `Ferry` + `FerryShare` (shipped via TestFlight)
- **Android app & Share Sheet (`android/`)** — `Ferry` (signed APK via GitHub Releases + built-in updater / Obtainium)

Whenever you add a user-facing feature, protocol capability, receive policy, destination option, UX improvement, or bug fix:
1. **Implement it across every applicable platform in the same change** (or explicitly track any platform that cannot support an OS-specific API with an equivalent native UX).
2. **Preserve wire compatibility** across all platforms:
   - TLS 1.3 ECDSA P-256 self-signed server cert + `server_cert_fp` channel-bound HMAC-SHA256 auth.
   - Fleet Key (`ferry://join?v=2&k=...`), 6-digit LAN PIN join (X25519 + HKDF-SHA256 + AES-256-GCM), and `Ask` mode (`Accept & Always Trust`).
   - mDNS `_ferry._tcp.local.` with `v=2`, `id`, `name`, `fleet`, `platform` (`macos` | `linux` | `ios` | `android`), `policy`, `inv=1`.
   - Streaming 1-pass SHA-256 transfers with constant O(1) memory (never load whole files into RAM).
3. **Keep UI polish consistent (follow the shared `xorvo-design` skill at `~/.agents/skills/xorvo-design/SKILL.md`):**
   - Obsidian (`#080908` dark / `#FDFEFB` light) + electric lime (`#C1FC4C` dark / `#366408` light) visual language and the shared sculpted Ferry icon (`ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png`).
   - macOS Menu Bar uses `NSStatusItem` + `NSPopover` (`400 × 486 pt`, anchored via `showBelowMenuItem`, never SwiftUI `MenuBarExtra(.window)`), continuous flat canvas, `21 pt` leading alignment, `5×5 pt` lime status squares, `2 pt` progress bars, and `QueueButtonStyle` press edge feedback.
   - Non-blocking bottom status feedback on mobile (never cover device cards or top controls; always auto-dismiss).
   - Live sending and receiving progress with tabular digits (`%`, bytes, rolling wire speed).
4. **Update and verify every affected platform before marking work done.**

## Build, Test & Ship Commands

### Rust Daemon & CLI (macOS / Linux)
```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --locked --release
./install.sh
```

### macOS Menu Bar App (`Ferry.app`)
```sh
./macos/build-app.sh --install
pkill -x FerryBar 2>/dev/null || true
open "$HOME/Applications/Ferry.app"
```

### iOS App & Share Extension (TestFlight)
- Edit `ios/project.yml` (never hand-edit `.xcodeproj`), regenerate with `cd ios && xcodegen generate`.
- Verify compile:
  ```sh
  cd ios && xcodebuild -project Ferry.xcodeproj -scheme Ferry -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
  ```
- Ship to TestFlight: `~/.agents/skills/ship-ios-app/scripts/testflight.sh .`

### Android App (Signed Release APK + GitHub Releases)
- Persistent release keystore lives outside git at `~/.config/xorvo-apps/ferry-android.jks` (never commit keystores or passwords).
- Build, unit-test, and sign release APK + `SHA256SUMS.txt` into `dist/`:
  ```sh
  ./android/build-release.sh
  ```
- Publish a GitHub Release on `xorvo/ferry` attaching `dist/ferry-android-v<version>.apk` and `dist/SHA256SUMS.txt` so both the in-app updater and Obtainium pick up updates automatically.
