# Ferry — Agent & Engineering Guide

Ferry transfers files and text across **macOS, Linux, iOS, and Android** over LAN and Tailscale. See the [README](README.md) for setup and the [protocol guide](docs/protocol-v2.md) for the shared HTTPS wire format.

## Cross-Platform Feature Parity Rule (Mandatory)

**Keep features and protocol behavior up to date on all four platforms.**

- **Rust daemon & CLI (`src/`)** — macOS & Linux
- **macOS Menu Bar app (`macos/Sources/FerryBar/`)** — `Ferry.app`
- **iOS app & Share Extension (`ios/`)** — `Ferry` + `FerryShare` (shipped via TestFlight)
- **Android app & Share Sheet (`android/`)** — `Ferry` (signed APK via GitHub Releases + built-in updater / Obtainium)

Apply these rules to user-facing features, protocol changes, receive policies, destinations, UX improvements, and bug fixes.

1. **Implement it across every applicable platform in the same change** (or explicitly track any platform that cannot support an OS-specific API with an equivalent native UX).
2. **Preserve wire compatibility** across all platforms.
   - Preserve TLS 1.3 support. The current receivers also allow TLS 1.2. Bind HMAC-SHA256 proofs to the observed fingerprint of the self-signed ECDSA P-256 server certificate.
   - Keep Fleet visibility and approval controls per device. Test Request to Join (four-digit comparison), PIN invitation (six digits), QR/link import, and the authenticated peer directory.
   - Distinguish Accept Once from Accept & Trust in Ask mode. Only the trust decision should return a Fleet token with a transfer approval.
   - Advertise `_ferry._tcp.local.` with `v=2`, `id`, `name`, `platform`, and `p` (policy). Preserve conditional fields `ts`, `fleet`, `fn`, `ap`, and `inv`.
   - Stream file content with bounded memory and verify SHA-256 receipts. Rust hashes during upload. Mobile senders use a separate streaming hash pass.
3. **Keep UI polish consistent (follow the shared `xorvo-design` skill from `xorvo/setup` at `skills/xorvo-design/SKILL.md`, installed locally at `~/.agents/skills/xorvo-design/SKILL.md`):**
   - Obsidian (`#080908` dark / `#FDFEFB` light) + electric lime (`#C1FC4C` dark / `#366408` light) visual language and the shared sculpted Ferry icon (`ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png`).
   - macOS Menu Bar uses `NSStatusItem` + `NSPopover` (`400 × 486 pt`, anchored via `showBelowMenuItem`, never SwiftUI `MenuBarExtra(.window)`), continuous flat canvas, `21 pt` leading alignment, `5×5 pt` lime status squares, `2 pt` progress bars, and `XorvoRowButtonStyle` press edge feedback.
   - Non-blocking bottom status feedback on mobile (never cover device cards or top controls, always auto-dismiss).
   - Live sending and receiving progress with tabular digits (`%`, bytes, rolling wire speed).
4. **Update and verify every affected platform before marking work done.**

## Release-by-Default Rule (Mandatory)

**Always release after shipping user-facing changes unless the user explicitly says not to release yet.** The maintainer develops across multiple machines and phones; leaving changes uncommitted or unreleased causes duplicate work and stale devices.

When finishing any user-facing change, bug fix, or UI/protocol improvement:
1. **Bump versions in lockstep** across `Cargo.toml` (+ `Cargo.lock`), `macos/build-app.sh` (`CFBundleShortVersionString` & `CFBundleVersion`), `ios/project.yml` (`MARKETING_VERSION`, then regenerate with `xcodegen generate`), and `android/app/build.gradle.kts` + `android/build-release.sh` (`VERSION_NAME` & incremented `VERSION_CODE`).
2. **Commit and push `main` to `origin`** (never leave finished work stranded on one dev machine).
3. **Ship every affected platform immediately:**
   - **macOS (local machine):** `cargo build --release --locked && ./install.sh`, `./macos/build-app.sh --install`, and relaunch `Ferry.app`.
   - **Android:** run `./android/build-release.sh` (using the persistent keystore at `~/.config/xorvo-apps/ferry-android.jks`) and publish a GitHub Release `v<version>` on `xorvo/ferry` attaching `dist/ferry-android-v<version>.apk` and `dist/SHA256SUMS.txt` so the in-app updater and Obtainium immediately pick it up.
   - **iOS:** run `~/.agents/skills/ship-ios-app/scripts/testflight.sh .` and wait until the build is `VALID` / `IN_BETA_TESTING` on TestFlight.
   - **Desktop release tarballs (when packaging):** attach any built desktop tarballs to the same GitHub Release.

## Build, test, and package

Run commands from the repository root. See [installation instructions](README.md#install) for installing the desktop service and menu bar app.

### Rust daemon and CLI

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo build --locked --release
./scripts/package.sh
./scripts/test-install.sh
```

The packaging script bundles the CLI, installer, README, protocol guide, and screenshots. Run the install smoke test with only the current platform’s tarball in `dist/`. It uses a disposable home and service shims.

### macOS menu bar

Run `./macos/build-app.sh` to build `dist/Ferry.app`. For local testing, quit any running copy of the menu bar app, then run the following with the current daemon installed.

```sh
./macos/build-app.sh --install
open "$HOME/Applications/Ferry.app"
```

### iOS app and Share Extension

Edit `ios/project.yml` and regenerate the project with XcodeGen. Keep the App Group in sync across both targets and `FerryConstants.appGroupID`.

```sh
(cd ios && xcodegen generate)
xcodebuild -project ios/Ferry.xcodeproj -scheme Ferry -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

For a requested TestFlight release, the maintainer’s local shipping command is `~/.agents/skills/ship-ios-app/scripts/testflight.sh .`.

### Android app and share target

Use JDK 17 and Android SDK platform 35. To run unit tests and build a debug APK without release credentials, use the Gradle wrapper.

```sh
(cd android && ./gradlew testDebugUnitTest assembleDebug)
```

For a release, set `FERRY_VERSION_NAME` and increment `FERRY_VERSION_CODE`. Check that the existing signing key and its environment file are present under `~/.config/xorvo-apps/` before running `./android/build-release.sh`. The files are `ferry-android.jks` and `ferry-android.env`. The script can generate a new key on a fresh machine. Updates to existing installations require the original signing key. Never commit keystores or passwords.

Attach `dist/ferry-android-v<version>.apk` and `dist/SHA256SUMS.txt` to the matching GitHub release on `xorvo/ferry`. The in-app updater reads the latest release and checks the APK digest when available.
