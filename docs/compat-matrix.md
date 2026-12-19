# Blackbird compatibility matrix

Status of apps and protocols Blackbird is tested against.

| Symbol | Meaning |
|--------|---------|
| ✅     | Works as expected; no known issues. |
| ⚠️     | Works with caveats — see Notes column. |
| ❌     | Known broken / out of scope. |

## macOS releases

| macOS | Status | How it is verified                                                                                      | Notes                                                                                                   |
|-------|--------|----------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| 14 Sonoma   | ⚠️ | Deployment floor (`LSMinimumSystemVersion 14.0`); compiled against, not executed on CI (GitHub retired `macos-14`). | No known issues; last hands-on soak predates v0.8. Report regressions.                                  |
| 15 Sequoia  | ✅ | PR CI: build + full suite + both launch smokes on `macos-15` (Xcode 16.4, macOS 15 SDK).                   | The oldest SDK still compiled against.                                                                  |
| 26 Tahoe    | ✅ | PR CI on `macos-26` (Xcode 26.6, macOS 26 SDK — the SDK release DMGs ship with); nightly TSAN + soak; daily driver. | Liquid Glass opt-in comes from linking the 26 SDK. Native tab-strip hit-testing quirk handled (v0.5.1). |
| 27          | ✅ | PR CI on GitHub's `xcode-27` image — runs **on macOS 27** with Xcode 27 / the macOS 27 SDK: build, full suite, Release universal, both smokes; nightly windowed-rendering soak. Locally: warning-free build + full suite under Xcode 27. | Release DMGs still link the macOS 26 SDK (the `xcode-27` image carries a beta Xcode 27). SDK-header sweep found no 27.0 deprecation reachable on arm64; the Intel-only `MTLStorageMode.managed` / `isLowPower` paths are confined to the x86_64 slice. |

## Apps

| App / protocol     | Tested version  | Status | Scenarios verified                                                  | Notes                                                                                  |
|--------------------|-----------------|--------|---------------------------------------------------------------------|----------------------------------------------------------------------------------------|
| Claude Code        | latest CLI      | ✅     | TUI, paste, ⌘C copy, ⌘V paste, OSC 8 click, find (⌘F), large output | Daily driver — Blackbird's design target. Its REPL runs in the alt screen with DEC 1000/1002/1003/1006 mouse reporting on for the whole session; ⌘-click link opening works *through* that grab (issue #30). OSC 8 emission depends on `TERM` containing `kitty`, which Blackbird sets when the bundled kitty terminfo installs.                        |
| vim                | 9.1             | ✅     | Scrollback, mouse, ⌘C copy, modifyOtherKeys, true-color              | `TERM=xterm-kitty` (set by Blackbird) is auto-detected.                                |
| neovim             | 0.10            | ✅     | LSP UI, true-color, modifyOtherKeys, Kitty keyboard flags 1+8        | --                                                                                     |
| Emacs (terminal)   | 29              | ✅     | modifyOtherKeys (Ctrl+. and similar), true-color                     | `M-x set-input-mode` works. xterm-256color compat path exercised.                      |
| tmux               | 3.5a            | ⚠️     | Scrollback, mouse, paste, attach/detach                              | OSC 7 is not proxied across panes — multiplexer evades the SSH trust gate (KNOWN_ISSUES § "OSC 7 trust over SSH"). |
| zellij             | 0.40+           | ⚠️     | Scrollback, layouts                                                  | Multiplexer caveats same as tmux.                                                      |
| ssh (OpenSSH)      | 9.x             | ✅     | OSC 7 trust gate engaged                                             | Remote `cwd` is dropped; trust gate fails closed (KNOWN_ISSUES).                       |
| mosh               | 1.4             | ✅     | OSC 7 trust gate engaged                                             | Same as ssh.                                                                           |
| fzf                | 0.55+           | ✅     | UTF-8 box drawing, true-color, fast key responsiveness               | --                                                                                     |
| git (less pager)   | git 2.45+ / less 643+ | ✅ | Scrollback, find, OSC 8 hyperlinks                                   | `LESS=-R --use-color`.                                                                 |
| bat                | 0.24+           | ✅     | true-color                                                           | --                                                                                     |
| lazygit            | 0.42+           | ✅     | mouse, scrollback                                                    | --                                                                                     |
| gh (GitHub CLI)    | 2.x             | ✅     | OSC 8 hyperlinks                                                     | --                                                                                     |
| ranger             | 1.9.x           | ✅     | mouse, true-color                                                    | --                                                                                     |
| htop / btop        | latest          | ✅     | true-color, redraw stress, mouse                                     | --                                                                                     |
| Sixel              | n/a             | ❌     | --                                                                   | **Out of scope.** Blackbird does not implement image protocols (locked non-goal).      |
| Kitty graphics     | n/a             | ❌     | --                                                                   | **Out of scope.** Same rationale.                                                      |
| AppleScript        | n/a             | ❌     | --                                                                   | **Out of scope.** Blackbird is not scriptable (locked non-goal).                       |

## Manual checklist (Connor)

For each ✅ entry, periodically re-verify:

1. Boot Blackbird (Debug build is fine).
2. Open the listed app in a Blackbird tab.
3. Exercise every Scenario in the row.
4. Update Tested version in this file if it bumped.
5. Note any new issues in `KNOWN_ISSUES.md` and downgrade the row's Status to ⚠️.
6. Commit the doc change in the same commit as any related fix.

## Where the byte-level contracts are pinned

The matrix above describes USER-VISIBLE compat status. The byte-level
protocol contracts those apps depend on are pinned by automated tests:

| Contract                                | Pin location                                                        |
|-----------------------------------------|---------------------------------------------------------------------|
| XTGETTCAP `TN`/`Co`/`RGB`/`Smulx`/`Setulc` + every bundled-terminfo cap | `core/tests/xtgettcap.rs` (hex-byte assertions), `core/tests/xtgettcap_terminfo_parity_blind.rs` (terminfo parity). |
| modifyOtherKeys `CSI 27;<mod>;<cp>~`     | `Tests/BlackbirdTests/KeyEncoderAdversarialTests.swift`             |
| Kitty / mOK / legacy precedence          | `Tests/BlackbirdTests/KeyEncoderProtocolPrecedenceTests.swift`      |
| Kitty keyboard flags 1 / 2 / 8 / 16 †    | `Tests/BlackbirdTests/KittyKeyboardProtocolTests.swift`             |
| OSC 8 emit + scrollback retain + click   | `Tests/BlackbirdTests/HyperlinkTests.swift`                         |
| Cursor shape (DECSCUSR)                  | `Tests/BlackbirdTests/CursorShapeTests.swift`                       |
| OSC 7 SSH trust gate                     | `Tests/BlackbirdTests/CwdTests.swift`                               |
| OSC 133 prompt marks                     | `Tests/BlackbirdTests/OSC133Tests.swift`                            |
| Alternate scroll (DEC 1007, since v0.8.1): the wheel sends ↑/↓ on the alternate screen when the program has not enabled mouse reporting | `Tests/BlackbirdTests/AlternateScrollWheelBlindTests.swift`, `core/tests/alternate_scroll_mode_bits.rs` |
| OSC 52 paste (defense-in-depth, opt-in)  | Covered in `core/` and `Tests/BlackbirdTests/HostileInputIntegrationTests.swift` |
| URL detection (http/https/mailto open; `ftp://` matched by the detector but rejected by the allowlist, never clickable) | `Tests/BlackbirdTests/URLDetectorTests.swift`, `HyperlinkTests.swift` |
| IME astral-plane glyphs                  | `Tests/BlackbirdTests/IMEAstralRectTests.swift`, `IMETests.swift`   |
| BBTerm FFI memory invariants             | `Tests/BlackbirdTests/BBTermLifetimeTests.swift`, `core/tests/`     |

If you intentionally bump a contract (e.g., adding a new XTGETTCAP cap),
update the corresponding pin test in the same commit. CI will fail the build
if the contract drifts without a test update.

† Kitty flags row caveats live in `KNOWN_ISSUES.md` § "Kitty flag 4 / 16
— US-layout only": flag 4 reports the shifted alternate only for ASCII
letters and US-layout symbols; other layouts get no alternate-key field
(Carbon `UCKeyTranslate` plumbing deferred); flag 16 elides associated-text when
it equals the base codepoint and does not synthesize for IME multi-scalar
commits.

## Not yet covered

Scenarios that have never been exercised against Blackbird. Absence
from the table above is not a ✅ — treat these as unknown until someone
runs the manual checklist on them.

- **helix** and **kakoune** — never run; Kitty keyboard / true-color /
  mouse status unknown.
- **zsh-autosuggestions** and **fzf-tab** — never exercised, in
  particular against the automatic `ZDOTDIR` shell-integration
  bootstrap and OSC 133 prompt marks.
- **Codex CLI** — its OSC 10/11 startup colour probe was the driver
  for enabling colour-query replies (issue #24), but a full TUI pass
  (paste, mouse, resize, find) has not been done.

## Ship status

Compat doc shipped 2026-04-30 as part of v0.2 (spec
`docs/superpowers/specs/2026-04-30-blackbird-v0.2-design.md`,
gitignored, local-only). Last reviewed 2026-12-19 against v1.0.0:
alternate scroll moved from "Not yet covered" to a contract row
(DEC 1007 shipped in v0.8.1); Kitty flag 4 footnote corrected (the
alternate-key field is omitted on other layouts, not a legacy
fallback). Previous reviews: 2026-09-09 against v0.8.0 and 2026-05-18
against v0.2.6.
