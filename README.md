# Ferry

A Rust prototype of the keyboard workflow for a small personal file-sharing cluster. Use it to try picking a receiver and choosing where a file should go.

**Preview only.** The eight destinations are fixtures. Ferry reads the file names supplied on the command line and never opens the files. This build has no receiver, network transport, device enrollment or installed file-manager extension. A successful dry run means the selection was valid.

## Try it

From this directory, run the picker with a Rust toolchain that supports edition 2024.

```sh
cargo run --locked -- demo
cargo run --locked -- demo "Kyoto guide.pdf" photo.jpg
```

| Key | Action |
| --- | --- |
| 1–8 | Preview the numbered destination |
| ↑ ↓ or j k | Move between rows |
| → or l | Choose a one-off folder or lifetime |
| Enter | Preview the highlighted choice |
| ← or h | Return to devices |
| Esc | Back or quit |
| q | Quit |

Try **→** then **5** on Studio PC. This previews a one-hour copy. Press **Enter** again to see that Downloads is still the default. **4** selects the offline iPad and leaves the transfer unsent.

## Scripted previews

```sh
cargo run --locked -- devices
cargo run --locked -- send "Kyoto guide.pdf" --to studio --folder Travel --dry-run
cargo run --locked -- send a.jpg b.jpg --to pixel --temp 1h --dry-run
```

The CLI rejects unavailable devices, unknown folders, conflicting overrides and attempts to send without `--dry-run`. Valid lifetimes are `15m`, `1h` and `24h`.

## Development

```sh
cargo fmt --check
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
```

The CLI and Ratatui picker share the destination model. The terminal presentation takes its palette and selection treatment from the [Cheers design system](https://github.com/xorvo/cheers/tree/main/design). The planned desktop receiver will run independently of both interfaces. Native file actions will submit transfers, and an optional menu-bar or tray view will show receipts.
