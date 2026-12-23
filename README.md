<p align="center">
  <img src="design/icon/Blackbird-1024.png" alt="Blackbird" width="160" height="160">
</p>

# Blackbird

A minimal, native terminal emulator for macOS. AppKit + SwiftUI, Metal-rendered, no config files.

## What it is

- **macOS-only.** Built to feel like something Apple could have shipped.
- **Minimal.** Tabs, no splits. Preferences live in a single native window.
- **Accurate.** VT parsing via Rust's `alacritty_terminal` — the same engine as Alacritty and Zed.
- **Fast.** 120 Hz on ProMotion, low input-to-pixel latency, GPU-rendered.

Not interested in: cross-platform, splits, session restore, profiles, plugins, scripting, config files, AI, inline images.

## Highlights

- **Rendering.** Metal GPU renderer hitting native 120 Hz on ProMotion. Per-row caching redraws only what changed.
- **Terminal compatibility.** 24-bit color, Kitty keyboard protocol, synchronized output, bracketed paste, mouse reporting, focus events, 100k-line scrollback (lazily allocated). Five underline styles with independent colors (LSP squigglies work).
- **Tabs.** Native `NSWindow` tab groups, per-tab shell session, confirmation before closing multi-tab windows.
- **Input.** Full IME support for CJK, dead keys, trackpad pinch-to-zoom.
- **Find.** ⌘F regex search across scrollback; ⌘⌥E for replace.
- **URLs.** ⌘-click opens `http`/`https`/`mailto` — including inside full-screen TUIs that have grabbed the mouse (Claude Code, vim, htop), since ⌘ isn't representable in the xterm mouse protocol and can safely stay terminal-local. `ftp`, `file://` and every other scheme are rejected by the URL allowlist, so they never underline on hover and never open — terminal output shouldn't be one click away from executing a local path. OSC 8 hyperlinks supported.
- **Escaping a TUI's mouse grab.** Hold ⌥ to take any mouse gesture back from an application that enabled mouse reporting: ⌥-drag selects text, ⌥-scroll reaches Blackbird's own scrollback, ⌥-right-click opens the context menu.
- **Clipboard.** ⌘C/⌘V with paste and copy scrubbing (strips C0 controls and Unicode bidi overrides). OSC 52 clipboard writes (Neovim, tmux `set-clipboard on`, `pbcopy`-style helpers over ssh) are off by default and enabled in Settings → Behavior → Security; writes are capped and scrubbed, and reads are never answered. OSC 4/10/11/12 colour queries are answered (rate-capped) so TUIs can detect light/dark; Settings → Behavior → Security turns that off.
- **Drag-and-drop.** File paths dropped onto the terminal are shell-quoted and forwarded to the foreground child. C0 / DEL / bidi-override bytes are stripped before send.
- **Notifications.** Programs that emit OSC 9 (iTerm2 form), OSC 777 `;notify;` or kitty OSC 99 reach Notification Center when the tab isn't the one you're looking at, and the tab pill gets a dot until you return; a bell in a background tab dots the tab too, and bounces the Dock icon while you are in another app, unless Settings → Behavior has Bell = Off and "Show notifications from programs" off. Claude Code doesn't auto-detect Blackbird as a notification target yet — run `claude config set preferredNotifChannel terminal_bell` once (or `iterm2` for OSC 9) and it will.
- **Accessibility.** VoiceOver navigates the terminal by character, word, and line. `.textArea` contract pinned by tests.
- **Color emoji.** Apple Color Emoji and any third-party COLRv1 / sbix / CBDT font rasterizes through a dedicated `bgra8` atlas alongside the mono coverage atlas.
- **Themes.** Default, Gruvbox, Solarized, Catppuccin. Dark by default; Settings → Appearance → Theme → Mode offers Light and Auto (follow system).
- **Shell integration (automatic).** On by default: zsh and fish get OSC 133 prompt marks and the ssh terminfo fix injected via environment (`ZDOTDIR` / `XDG_DATA_DIRS`) without touching your rc files; prompt-jumping with ⌘⇧↑/⌘⇧↓ just works. bash users source the bundled snippet manually. Settings → Behavior turns injection off for new sessions.
- **Fonts.** Hack Nerd Font Mono ships in the bundle. Any installed monospaced family is selectable.
- **Diagnostics.** Settings → Diagnostics surfaces hang reports and macOS crash reports with Copy / Reveal / Email actions. No upload, no SDK, no backend.
- **Auto-updates.** Sparkle 2.x, signed appcast.

## Keybindings

| Shortcut          | Action                           |
|-------------------|----------------------------------|
| ⌘T / ⌘N / ⌘W      | New tab / new window / close tab |
| ⌘⇧W               | Close window (all its tabs)      |
| ⌘1 … ⌘9           | Select tab 1–9                   |
| ⌘⇧[ / ⌘⇧]         | Previous / next tab              |
| ⌃⇥ / ⌃⇧⇥          | Cycle next / previous tab        |
| ⌘,                | Settings                         |
| ⌃⌘R               | Rename active tab                |
| ⌘C / ⌘V / ⌘A      | Copy / paste / select all (incl. scrollback) |
| ⌘K                | Clear viewport + scrollback      |
| ⌘⇧S               | Export scrollback to a file      |
| ⌘F / ⌘G / ⌘⇧G     | Find / next / previous           |
| ⌘E                | Use selection for Find           |
| ⌘⌥C / ⌘⌥R         | Find: toggle case sensitive / regular expression |
| ⌘⌥E               | Replace (in Find bar)            |
| ⌘+ / ⌘− / ⌘0      | Font bigger / smaller / reset    |
| ⌘⇧↑ / ⌘⇧↓         | Jump to previous / next prompt   |
| ⌘-click URL       | Open in default browser          |
| ⌘-drag            | Move window                      |
| ⌘ + right-drag    | Resize from nearest corner       |

## Install

Download the signed, notarized DMG from
[blackbird-terminal.com](https://blackbird-terminal.com) or the
[Releases page](https://github.com/conjfrnk/blackbird/releases/latest).
Universal binary — Apple Silicon and Intel, macOS 14 Sonoma through macOS 27.

Auto-updates ship through Sparkle once installed.

## Building

Requirements: macOS 14+, Xcode 16.4, 26.x or 27.x (CI builds with all three and runs the suite on macOS 15, 26 and 27; release DMGs use 26.x, which opts the app into Liquid Glass on macOS 26), Rust stable with both Apple targets, [`xcodegen`](https://github.com/yonaskolb/XcodeGen). Xcode 26+ needs the Metal toolchain component (`xcodebuild -downloadComponent MetalToolchain`) or `Shaders.metal` fails to compile.

```sh
xcodegen generate
scripts/build-core.sh
xcodebuild -project Blackbird.xcodeproj -scheme Blackbird build
```

The Xcode target runs `build-core.sh` as a pre-build step, so `xcodebuild build` alone works after `xcodegen generate`.

## Tests

```sh
# Rust core
cargo fmt --all -- --check
cargo clippy -p blackbird_core --all-targets -- -D warnings
cargo test  -p blackbird_core --lib --tests

# Swift
xcodebuild test \
  -project Blackbird.xcodeproj \
  -scheme Blackbird \
  -destination 'platform=macOS,arch=arm64'
```

The Debug scheme enables ASan and UBSan. Four cargo-fuzz targets for the core's FFI surface (input, reply storm, resize, text range) live in [`core/fuzz/`](core/fuzz/README.md).

## Performance

CI gates on parser throughput (`plain_text` ≥ 25 MiB/s, `binary_garbage` ≥ 15 MiB/s, `ansi_log` ≥ 30 MiB/s over 64 MiB payloads, best of up to 5 runs each) and long-session memory stability. Dev-machine numbers typically run 2–3× the floors.

See [`docs/benchmarks/throughput-2026-06-09.md`](docs/benchmarks/throughput-2026-06-09.md) for the current cross-terminal throughput comparison (vtebench + kitten bench; the older [`vtebench-2026-04-20.md`](docs/benchmarks/vtebench-2026-04-20.md) predates the 8 MB/s feed-cap fix).

## Security and known issues

Vulnerability reporting and threat model: [`SECURITY.md`](SECURITY.md).
Known polish items deliberately deferred: [`KNOWN_ISSUES.md`](KNOWN_ISSUES.md).

## License

MIT for Blackbird's own code ([`LICENSE`](LICENSE)). The terminal core links Apache-2.0 and MIT code (`alacritty_terminal`, `vte`, a few Rust crates), and the app bundles Sparkle and the Hack Nerd Font (including its Nerd Fonts symbol glyph sets: Font Awesome, Codicons, Weather Icons and others); their license texts are in [`THIRD_PARTY_NOTICES.txt`](THIRD_PARTY_NOTICES.txt), which also ships in the app at `Contents/Resources/`.
