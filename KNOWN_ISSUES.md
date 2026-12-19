# Known issues

Resolved items live in CHANGELOG.md under the release that fixed them.

Small list of deliberately-deferred polish items. If you hit one of these, it's documented, not forgotten.

## Shell integration auto-injection — bash, nested shells, stale ssh cache

Since the issue-#23 fix, Blackbird injects shell integration (OSC 133 prompt
marks + the ssh terminfo wrapper) automatically for **zsh** (`ZDOTDIR`
redirect) and **fish** (`XDG_DATA_DIRS` vendor conf.d) — no rc-file edits,
opt-out in Settings. Deliberate gaps and caveats:

**bash is manual.** A login bash (`-il`, what Blackbird spawns) ignores
`--rcfile`, and kitty's `--posix`+`ENV` bootstrap workaround is the most
fragile part of kitty's tree — rejected for now. Bash users source the
bundled `osc133.bash` / `ssh.bash` from `~/.bashrc` (path in each file's
header). Revisit if anyone asks.

**Nested interactive shells lose integration.** The zsh bootstrap restores
the user's real `ZDOTDIR` before their rc files run, so typing `zsh` inside
a session starts a shell that never sees the bootstrap (same trade kitty
and Ghostty make). The ssh wrapper is therefore absent in nested shells;
`TERM` is still `xterm-kitty`, so a nested `ssh` to a host without the
entry reproduces #23. Manual sourcing from `.zshrc` covers this for anyone
who nests routinely.

**A system `/etc/zshenv` that reassigns `ZDOTDIR` silently disables
integration.** zsh sources `/etc/zshenv` BEFORE `$ZDOTDIR/.zshenv`, so a
managed-fleet `/etc/zshenv` that sets its own `ZDOTDIR` redirects zsh away
from Blackbird's bootstrap before it ever runs — no OSC 133, no ssh
wrapper, no error (and the spawn-time `BB_ORIG_ZDOTDIR` is left in the
session env unconsumed). Same trade every ZDOTDIR-based integration
(kitty included) makes. Manual sourcing from `.zshrc` covers affected
fleets.

**A `.zshrc` that ASSIGNS `precmd_functions=(…)` silently disables
integration.** The zsh bootstrap defers loading to a one-shot entry in
`$precmd_functions` registered before `.zshrc` runs; a dotfile that
assigns the array wholesale (instead of appending or using
`add-zsh-hook`) wipes the loader, and prompt marks + the ssh wrapper
never load — with no error. Frameworks (oh-my-zsh, powerlevel10k) use
`add-zsh-hook` and are unaffected; hand-rolled dotfiles that assign the
array should append instead, or source the integration manually.

**Remote TERM is xterm-256color by default (v0.6.1); kitty TERM remotely
is opt-in.** v0.6.0 installed the kitty terminfo on remote hosts and kept
`TERM=xterm-kitty` there. Measured fallout (2026-07-07): tools that sniff
TERM strings for color depth instead of reading terminfo — Codex CLI's
composer bar, the npm `supports-color`/chalk ecosystem — treat an
unrecognized `xterm-kitty` without `COLORTERM` (which never survives ssh)
as ≤16-color and drop styling entirely, while VS Code "worked" purely
because its remote TERM is `xterm-256color`. The ssh wrapper therefore
now defaults to `TERM=xterm-256color` for every connection (kitty
KEYBOARD protocol still works remotely — apps negotiate it at runtime
via `CSI ?u`, which is TERM-independent). Export `BB_SSH_REMOTE_TERM=kitty`
to restore the v0.6.0 install-and-keep-kitty behavior (useful for
terminfo-reading tools like nvim's truecolor autodetect); its per-host
cache lives in `~/.local/state/blackbird/ssh-terminfo-hosts` — delete a
host's line if you wipe the remote `~/.terminfo` (successes are cached,
failures never are).

**fish ≥ 4.0 emits its own OSC 133 marks, so integrated fish sessions
double every mark.** fish 4.0 added native shell integration (A/B/C/D,
some with parameters like `A;click_events=1`, which the core accepts —
the payload slot is only validated for D). With Blackbird's osc133.fish
also loaded, the core receives each mark twice per prompt cycle;
consumers tolerate it (B/C/D are last-wins on `lastPromptMark`). The
doubled A used to register two prompt-ring entries per prompt; the ring
now drops an A that lands on the same absolute row as the newest entry,
which also absorbs fish's repaint-driven A (Ctrl-L, vi-mode toggle,
`commandline -f repaint`). Pre-existing since v0.6.0 (the doubling
predates the v0.6.2 B-wrap). Remedy sketch for the remaining doubled
B/C/D: early-return in osc133.fish when `$version` major ≥ 4 (native
coverage wins; keep the file for fish 3.x) — deferred because it inverts
the fish test expectations and the fish-3.x `functions -c` autoload path
is unverified on the dev machine.

**`funcsave fish_prompt` while integrated persists Blackbird's prompt
wrapper, not your prompt.** The fish B-mark wrap copies your
`fish_prompt` aside and shadows it; `funcsave fish_prompt` (the normal
way fish users persist an edited prompt) saves the WRAPPER body. Next
session the load guard detects the already-integrated body and skips
re-wrapping (no recursion, no error spam — the wrapper degrades to a
bare prompt that still emits B), but your prompt CONTENT is gone from
the saved function. Recovery: `functions -e fish_prompt; funcsave
fish_prompt` restores the autoloaded default (or re-`funced` your own).
kitty's fish integration shares this hazard.

**tmux is out of the wrapper's reach.** tmux substitutes its own
`default-terminal` for every pane's TERM, so what a TUI inside tmux
sees is decided entirely by the tmux config — local or remote, no ssh
wrapper can touch it. If tmux falls back to bare `screen` (old tmux, or
an unset `default-terminal`), string-sniffing TUIs drop styling inside
tmux under EVERY outer terminal, Blackbird included. Remedy is one line
of tmux config: `set -g default-terminal "tmux-256color"`.

## `xterm-kitty` is unknown after `sudo -i` / `su -` (another account's HOME)

**Symptom:** In a Blackbird tab, `sudo -i`, `sudo su -`, `su -`,
`sudo -u other -i` or `login` starts a shell where `clear`, `tput`, `less`,
`vim` and every other curses tool fail: `'xterm-kitty': unknown terminal
type.` (`clear`), `tput: unknown terminal "xterm-kitty"`, vim's `E558:
Terminal entry not found in terminfo`.

**Why:** Every tab gets `TERM=xterm-kitty`, and that only resolves because
Blackbird installs its bundled kitty terminfo into the launching user's
`~/.terminfo` (`78/xterm-kitty`). macOS's system terminfo
(`/usr/share/terminfo`) has no `xterm-kitty`, and nothing exports
`TERMINFO` / `TERMINFO_DIRS`. `sudo -i` and `su -` keep `TERM`
(sudoers(5): "The DISPLAY, PATH and TERM variables remain unchanged") but
reset `HOME` to the target account's; `login` likewise carries `TERM` over
into the target account's shell. ncurses then looks in `/var/root/.terminfo`
(or the other user's `~/.terminfo`) and finds no entry.

**Not affected:** the launching user's own shells and tabs, including
nested shells, and `ssh`: the ssh wrapper defaults the remote `TERM` to
`xterm-256color` (see "Remote TERM" above).

**Workarounds** (any one):

- Pick a `TERM` every account can resolve before switching:
  `export TERM=xterm-256color` and then `sudo -i`, or in one go
  `sudo TERM=xterm-256color -i` / `TERM=xterm-256color su -`. Inside an
  already-open elevated shell, `export TERM=xterm-256color` fixes that shell.
- For a single command rather than a login shell, `sudo -E command` runs it
  with your own environment, `HOME` included, so it still finds your
  `~/.terminfo` (needs sudoers permission to preserve the environment).
  It does nothing for `sudo -i` / `su -`, which always reset `HOME`.
- Install the entry for the other account from the bundled source, e.g.
  `sudo -u other tic -x -o ~other/.terminfo /Applications/Blackbird.app/Contents/Resources/kitty.terminfo`
  (`~root` for root). The app never updates that copy.

**Why it is documented, not fixed:** the kitty `TERM` is what gives
Shift+Enter and the kitty-gated OSC 8 links (see "OSC 8 emission depends on
`TERM` containing `kitty`" below), so falling back to `xterm-256color` for
every tab is not an option, and switching `TERM` per `sudo` / `su` call was
tried and was not safe. Pointing `TERMINFO` at the user's directory does not
work either: `sudo -i` discards it, and honouring it would have the other
account read terminfo from a directory the launching user can write.

## Move Tab to Window — minimized and fullscreen windows aren't offered

**Symptom:** The tab-pill context menu's "Move Tab to Window ▸" submenu omits minimized (Dock) windows and fullscreen windows; with only one other window and it minimized, the submenu is absent entirely. The submenu is also absent while the *source* window is fullscreen.

**Why (v1 scope decision, 2026-07-02):** A move into a minimized window would make the tab vanish into the Dock unseen; a splice into or out of a fullscreen group crosses Spaces on the sensitive fullscreen-reconfigure path (see the frame-save suppression in `c243128`). `TabMover.destinationEligible` enforces visible + non-fullscreen at menu build AND again at fire time. Windows on other Spaces are offered (they're `isVisible`); moving to one follows macOS's "switch to a Space with open windows" setting.

**Possible upgrades:** deminiaturize-on-move, or listing excluded windows as disabled items. Also: each submenu entry weakly references one representative window of the destination group — if that exact tab closes while the menu is open, the move is dropped (logged under subsystem `dev.conjfrnk.blackbird`, category `tabMove`) even though the rest of its group survives.

## Tab-merge titlebar flash on ⌘T

**Symptom:** Pressing ⌘T on a single-tab window briefly shows macOS's native `NSTabBar` before Blackbird's pill strip replaces it. The titlebar permanently grows from 32pt to 68pt for the lifetime of the multi-tab window group.

**Root cause:** The 36pt extension is enforced by `NSWindowTabGroup` inside AppKit. Every approach that collapses the band (removing the tab-bar view, `toggleTabBar`, styleMask twiddling) either no-ops or detaches the window from its group and destroys the titlebar accessory.

**Why it's deferred:** Two fixes exist, neither small:

1. **Ghost-tab trick** — open a hidden `alphaValue = 0` window at app launch and merge it so the first real window starts already-multi-tab. Trade-off: every single-tab window now shows the 36pt band even when the user has only one tab. Also needs careful filtering of the ghost from `tabGroup.windows` in the pill strip.
2. **Custom tabs (no `NSWindowTabGroup`)** — re-implement tabs as child views of one window. Roughly a day of rewrite: new-tab creation, IME first-responder coupling, ⌘` cycling, drag-to-separate, cross-Space behavior. WezTerm takes this route.

Two previous attempts to suppress the AppKit animation (`43f5356`, `dd4bd96`) were reverted (`1c9a68f`, `3e58665`) after causing regressions — one beach-balled ⌘T.

**Status: won't-fix (2026-04-24).** Two careful attempts — `43f5356` (CATransaction + `NSAnimationContext` suppression) and `dd4bd96` (three-layer suppression + `toggleTabBar` inside the merge transaction) — triggered a beachball hang on ⌘T and were reverted. Neither Option 1 (ghost tab) nor Option 2 (custom tabs without `NSWindowTabGroup`) is worth the trade:

- Ghost-tab forces every single-tab window to show the 36pt band permanently, trading a one-frame flash for a full-session visual regression.
- Custom tabs is a full-day refactor with real IME / responder-chain coupling risk; a broken IME is a worse regression than the flash.
- No new macOS 14–15 API exposes a way to collapse the 36pt reservation or suppress the merge animation.

The flash is documented rather than fixed. If Apple ships a suppression API in a future macOS, revisit.

## Combining marks are stored but not drawn

A character followed by combining marks draws as the base character alone. `e` + U+0301 shows `e`, not `é`; Thai vowel and tone marks, Hebrew and Arabic points, the non-spacing signs of Indic scripts and Vietnamese written in decomposed form lose their marks on screen. Precomposed characters (`é` as U+00E9, which is what most programs and keyboards produce) are unaffected.

The marks are kept on the base cell, so the cursor advances correctly, and copy, find and VoiceOver see the full text. The plain-text URL detector reads base characters only, so a URL containing a decomposed character is detected, and opens, without its marks (`…/café` written as `e` + U+0301 opens `…/cafe`); OSC 8 hyperlinks carry their own target and are unaffected.

Why: the renderer looks glyphs up by a single scalar (`GlyphKey.scalarValue` in `GlyphAtlas.swift`) and never reads a cell's zero-width list. Drawing them needs the atlas keyed on the whole cluster and the cluster shaped as one run; the ZWJ emoji entry below has the same cause and the same fix.

## Color emoji — ZWJ sequences

Not supported: ZWJ sequences like 👨‍👩‍👧 (family) still render as the base 👨 scalar because atlas keys are single `UnicodeScalar`. Proper grapheme-cluster keying is future work — a rare enough case that it stayed out of v1.

The cursor advance does match `string-width` (what Ink / Claude Code measure with): a ZWJ sequence or an emoji plus skin-tone modifier is one 2-cell glyph, and the ZWJ, modifier and joined emoji ride on the base cell's zerowidth list, so copy returns the whole sequence. A skin-toned 👍🏽 therefore draws as the plain 👍. A text-default (width-1) base such as ✌ or 🏋 followed by a skin-tone modifier is widened in place first, the same way a VS16 base is. Not covered: a text-default base followed by a ZWJ with no VS16 and no modifier (❤‍🔥) still advances by the per-scalar sum (3 cells vs `string-width`'s 2), and a narrow base already sitting in the last column (✌ at column 80, then 🏽) keeps the modifier as a standalone glyph on the next row, like the VS16 last-column case.

## Ctrl+Space never reaches the terminal while macOS's input-source shortcut is on

macOS reserves Ctrl+Space (and Ctrl+Shift+Space) for "Select the previous
input source" once a second keyboard layout is enabled. The window server
consumes the chord before any app sees it, so tmux / Emacs / vim never get
NUL, in Blackbird and every other Mac terminal (widely reported: the system
shortcut "takes precedence over application-specific shortcuts"; the
documented fix is turning the shortcut off). Treated as not fixable in the
app: a local event monitor can only act on events the system delivers, and an
interceptor + Settings toggle for it could not be verified against a real
keyboard (events posted straight to a process bypass the window server's
hotkey handling, so they prove nothing), i.e. likely dead, misleading UI. A
patch for that approach is NOT shipped. Workaround: System Settings → Keyboard → Keyboard
Shortcuts → Input Sources → untick "Select the previous input source" (and the
"next" one for Ctrl+Opt+Space). Ctrl+Return is different — AppKit consumes it
inside `NSApplication.sendEvent` — and *is* fixed (`ContextMenuKeyInterceptor`).

## Replies inside a DEC 2026 synchronized update can leave out of query order

A program that sends queries between `CSI ? 2026 h` and `CSI ? 2026 l` can read the replies in a different order than it asked. A colour query (OSC 4/10/11/12) followed by DA1 or CPR gets the DA1 / CPR reply first, and XTVERSION / DECRQSS / XTGETTCAP replies overtake the reply to any earlier query in the block. Outside a synchronized update the core keeps query order (it cuts the input before every ESC that can start a query or end a string and drains colour replies after each piece, and an unterminated OSC is ended by the ESC that follows it), so the colour-query-then-DA1 sentinel works there. Inside one a sentinel client sees the DA1 reply first and concludes colour queries are unsupported, and the late colour reply is then typed into the shell as `ESC ] 11 ; rgb:...` text.

Why: the vendored `vte::Processor` buffers every byte of a synchronized update and replays the whole buffer in one `parser.advance` call when the ESU arrives (or the 150 ms timeout or the 2 MiB buffer limit forces it). The alacritty-driven replies (DA1, CPR, DSR, DECRQM, kitty `CSI ? u`) fire inline during that call, while colour replies must wait for it to return (they need the palette, which is unreadable under alacritty's `&mut Term` borrow) and are drained after all of them. The side parser answers XTVERSION / DECRQSS / XTGETTCAP the moment their bytes arrive, because it must see raw bytes at arrival so OSC 7 / OSC 133 are neither delayed nor double-fired by the replay. Fixing it means replaying the buffer segment by segment inside the vendored crate and holding the side parser's replies until the same moment. Deferred: BSU / ESU exists to bracket repaint output, not queries, so a query inside one is unusual.

## Kitty flag 4 / 16 — US-layout only

**Flag 4 (`reportAlternateKeys`)** emits `base:shifted` for every ASCII letter and for the 21 US-layout shifted symbols (`!`→`1`, `@`→`2`, …, `|`→`\`). The Kitty key-code field is `unicode-key : shifted-key : base-layout-key`, so the shifted codepoint occupies the second sub-field; the third (base-layout / alt-layout) field is omitted because macOS exposes no per-key alternate-layout codepoint. (Through v0.2.9 this emitted `base:0:shifted`, which misread the spec — a literal `0` in the shifted slot and the real shifted value pushed into the base-layout slot — so a spec-compliant TUI read shifted-key = U+0000. Fixed to the spec-correct `base:shifted` shape.) Non-US layouts (German QWERTZ, Dvorak, BÉPO, …) still see only the shifted char with no alt-layout slot — the reverse lookup would need Carbon's `UCKeyTranslate` + current-layout plumbing, deferred to a dedicated session.

**Flag 16 (`reportAssociatedText`)** emits the produced text as a trailing `;<utf32>` section for the single-key press case, elided when the text equals the base codepoint (saves bytes; spec says parsers treat "absent" as "text=base"). IME-committed multi-scalar text (e.g. Chinese pinyin commits, ZWJ emoji composed via input methods) goes through `insertText` directly and doesn't synthesize a flag-16-style key event — Kitty's spec doesn't define IME commit as a keystroke, so no reasonable TUI expects it.

## Claude Code hyperlinks — the residuals after issue #30

⌘-click now opens links through a TUI's mouse grab (issue #30, v0.8.0).
Three related things are deliberately NOT fixed:

**`file://` links from Claude Code stay inert.** Claude Code hyperlinks
every file path it prints (`ESC]8;;file://<path>`). Those cells carry OSC 8
attribution, but `OSC8URLPolicy` rejects the scheme, so there is no
underline, no tooltip, and no click — by design, see the section below.
kitty / iTerm2 / WezTerm open them; Blackbird won't hand a
terminal-supplied path to `NSWorkspace.open`.

**OSC 8 emission depends on `TERM` containing `kitty`.** Claude Code's
hyperlink gate is `supports-hyperlinks` plus an allowlist of
`TERM_PROGRAM` values (ghostty / Hyper / kitty / alacritty / iTerm.app /
iTerm2) and one `TERM.includes("kitty")` check. `TERM_PROGRAM=Blackbird`
is on nobody's list, so the kitty `TERM` is the only thing that makes it
emit OSC 8 at all. If the bundled kitty terminfo can't install, `TERM`
falls back to `xterm-256color` and Claude Code **drops link targets
entirely** — it prints the label with no href, so no terminal-side fix
can recover them. Spoofing `TERM_PROGRAM` would get us on the allowlist
and is exactly the identity lie whose blast radius the v0.6.1 same-day
correction documents (see "Remote TERM" above); the real fix is upstream
allowlist entries. Over SSH the remote `TERM` is `xterm-256color` for the
same reason, so a remote Claude Code loses hyperlinks too.

**A URL that an application hard-wrapped itself opens truncated.**
`URLDetector`'s wrap-join needs the match to end at the last column, the
next row to begin with a URL-safe character, AND (on the primary screen) the
core's soft-wrap bit (`WRAPLINE`) on the row's last cell — the terminal itself
must have wrapped the row, not a line break ended it. An app that does its own
wrapping — Claude Code writes each row independently with `CR` + cursor
motion, and indents continuation rows — fails the first two, and one that
hard-wraps with an explicit `CR`/`LF` at exactly the last column, unindented,
fails the third, so a plain-text URL split across rows resolves to its
first-row fragment and ⌘-click navigates somewhere shorter than intended.
The soft-wrap gate is deliberate: without it a URL that merely ENDS at the
last column before a real newline (`printf 'https://…\r\nDone\r\n'`) opened
the next line's text glued on, under an underline covering only the real URL.
Does NOT affect Claude Code's own linkified URLs: those carry OSC 8, and
OSC 8 attribution wins over the regex detector, with the full href on every
row-span.

**On the alt screen, a URL that ends at the last column still absorbs the next
line.** tmux, screen and full-screen TUIs (`less`, `vim`, Claude Code's REPL)
run on the alt screen (`?1049`) and place every row with cursor addressing, so
a URL they genuinely wrap carries no `WRAPLINE` bit — the same as a URL that
merely ends at the last column before a hard newline. The two cannot be told
apart from the grid, so on the alt screen `URLDetector` keeps the old
edge-plus-URL-safe-leader guess (`rowContinues`), and the original wrong-page
shape (`printf 'https://example.com/<60 a>\r\nDone\r\n'` on an 80-column grid,
inside tmux) still reproduces there: ⌘-click / Copy Link use `…aaaaDone` while
the underline covers only row 0. The host/port/leader guards still apply, so
this is a wrong-page, not a host-change, risk. Narrowing the fallback would
break every genuinely wrapped URL inside tmux, which is the common case; the
real fix needs the multiplexer to mark its wraps.

**The anchor/href divergence gate can over-block a wrapped bare URL.**
When Claude Code auto-linkifies a bare URL whose text is the href, and
its own hard wrap splits the URL *inside the host*, the row-local anchor
walk sees a truncated host (`https://gith`) and the anti-phishing gate
blocks the click with only a log line. Reachability is low (the wrapper
moves an over-long token to a fresh line before breaking it, so the break
lands deep in the path unless the content width is under ~20 columns) and
the safe fix is not cheap: prefix tolerance is unsound — an anchor of
`https://apple.com` IS a prefix of `https://apple.com.evil.tld/x`, which
is precisely the phishing shape the gate exists to catch. Revisit with a
multi-row anchor reconstruction if anyone hits it.

## `file://` URLs are intentionally not clickable

Only `http`, `https` and `mailto` are clickable (`mailto:` from bare email-shaped strings and OSC 8 hyperlinks). The scrollback URL detector also matches `ftp://`, but the allowlist rejects it, so it never underlines or opens. `file://` is deliberately excluded — we don't want to give a terminal-pasted string the ability to open a local path just by being clickable.

If you actually want to open a local path, drag the file into the terminal or use `open path/to/file` in the shell.

## OSC 7 trust over SSH — limitations kept

The gate itself (`PTY.classifyForegroundNamespace()`, fail-closed `.local` / `.remote` / `.unknown`) shipped in v0.1.15 — see CHANGELOG.md. Two limitations remain:

Limitation kept: a remote shell running inside a multiplexer (tmux/screen) on the local host evades the gate, because the multiplexer's server detaches from the original PTY and `proc_listpids` from the terminal can't see across the boundary. Multiplexers also don't generally proxy OSC 7 across, so the practical exposure is low.

Limitation kept (audit fix-#23, 2026-05-11 — accepted as designed): a renamed / aliased / statically-linked ssh-clone whose basename isn't in `remoteShellBinaryBasenames` (e.g. a user-installed `mysshwrapper` that IS the ssh transport with no descendant `ssh` process) classifies as `.local`, so OSC 7 cwd inheritance trusts the remote path. The audit-recommended mitigation (gate on a fixed list of "known-safe local-shell paths" like `/bin`, `/usr/bin`, `/opt/homebrew/bin`, `~/.local/bin`) would over-fire on legitimate custom installs (MacPorts at `/opt/local/bin/*`, cargo at `~/.cargo/bin/nushell`, user-built shells), trading a real UX cost for a niche security fix. The project's chosen posture (per the comment on `remoteShellBinaryBasenames` in `ForegroundProcessProbe.swift` — "A false negative (an unlisted wrapper fronting a remote shell) is the security risk: when in doubt, add") is to expand `remoteShellBinaryBasenames` when a new canonical wrapper appears, rather than introduce path-based heuristics. v1.0 hardening: revisit if mysshwrapper-shaped tooling becomes common in the field.

Limitation kept (pty-3b): while a remote-shell binary (`ssh -N … &`, `kubectl port-forward … &`, `docker logs -f … &`) is anywhere under the foreground process group's leader OR under the shell — so a background job still counts when `vim`/`make` holds the terminal — the gate drops every OSC 7. The tty does not say which process wrote it, and background jobs can write (`tostop` is off by default), so trusting them would let a backgrounded `ssh host` steer where ⌘T opens. ⌘T itself stays correct: a dropped report sets `TerminalSession.lastKnownCwdIsStale`, and `CwdResolver` then reads the shell's live cwd from the kernel. The title-bar proxy icon still follows `lastKnownCwd`, so it stays on the last directory the shell reported before the job appeared. Residual: the walk follows parent links, so a job that is nobody's descendant any more (reparented to launchd: `ssh -f`, `(ssh -N host &)`, `nohup sh -c 'ssh … &'`) is outside it; if such a job keeps the tty as stdout it can still write an OSC 7 that is trusted while the shell is otherwise idle. Closing that needs a tty-wide process scan (and `ssh -f` detaches from the controlling terminal, so even that is partial).

## v0.1.9 hardening-sweep deferrals (2026-04-24)

A multi-agent review + blind-test pass surfaced 67 unique findings. The critical / high-severity items shipped across commits `f18d00e..53c17a7`; the items below are legitimately deferred because they touch public API shape, require architectural changes, or need test-host seams that don't exist yet.

- **Kitty flag 4 for non-US keyboard layouts** (F-S3-013 / KNOWN_ISSUES § "Kitty flag 4 / 16"). Still needs Carbon `UCKeyTranslate` + current-layout plumbing.
- **Secure-input indicator badge — built, then removed by decision (SPR-006).** The Secure Keyboard Entry lock indicator was implemented (`035300d`) and then deliberately removed (`e0d8f9e`, 2026-04-20): the lock icon destabilised multi-tab titlebar-accessory stacking (two right-anchored accessories don't stack reliably across tabbed windows), and the protected-input state is conveyed by *who owns secure input*, not a titlebar lamp. The actual protection — `TerminalView`'s `EnableSecureEventInput()` / `DisableSecureEventInput()` bracketing on focus gain/loss (Terminal.app parity) — is untouched. Won't reintroduce unless a stable multi-tab accessory placement justifies it.
- **Blind test flakiness in cumulative ASan run** (internal). `PTYLifetimeRaceTests` and a few sibling tests pass in isolation but trigger ASan cumulative-allocation aborts when the full suite runs in one xctest process. Gated behind `BB_RUN_FLAKY_PTY_TESTS=1` until we understand whether the cause is our code or the xctest runner's ASan accounting.

Full triage ledger in `docs/superpowers/reviews/v0.1.9-sweep/triage.md` (gitignored, local-only).

## v0.2 cycle additions (2026-04-30)

The v0.2 design (`docs/superpowers/specs/2026-04-30-blackbird-v0.2-design.md`, gitignored, local-only) closed F-S5-021 / F-S7-001 and shipped the Diagnostics tab (all in CHANGELOG.md under 0.2.0); one surface it added still warrants an entry:

- **End-to-end input→draw latency gate — split between PR-CI plumbing pin and nightly real-window measurement (P4.6, 2026-05-09)**. The PR-CI `latency-gate` job (renamed from "Latency gate — p50/p99 regression check" to "Latency probe plumbing format pin") is explicitly plumbing-only: it runs `LatencyHarnessTests`, which calls `markKeystroke()` and `markPresented()` back-to-back so deltas are ~0 µs and the LATENCY_P50_MS=6.0 / LATENCY_P99_MS=20.0 thresholds are unreachable by construction. That job exists to pin the probe's log-line FORMAT and the bench-script regex against drift — nothing more. The honest end-to-end measurement now lives in `Tests/BlackbirdTests/RealLatencyProbeWindowedTests.swift`, gated behind `BB_RUN_LATENCY_PROBE=1` (set only by `nightly-soak.yml` via `TEST_RUNNER_BB_RUN_LATENCY_PROBE=1`). That nightly test creates a real `NSWindow` + `MTKView`, drives synthesized `NSEvent.keyDown` events through `NSApp.sendEvent`, pumps the runloop until frames present, and asserts `max > 0.5 ms` (real frame latency, not the back-to-back ~0 µs the synthetic harness measures). The test pre-flights `MetalRenderer.didFrameSkipLastRender` after the first draw — if the xctest host's windowing stack can't acquire a `CAMetalLayer` drawable (a known limitation of GHA's hosted-macOS virtual display — seen on macos-14 and still on macos-26 — and also of `xcodebuild test` on dev machines without an attached display), the test throws `XCTSkip` with a clear "windowed Metal probe cannot acquire drawable" reason. The nightly sentinel grep accepts EITHER `passed` (real measurement landed) OR `skipped` (host can't acquire drawable) but FAILS LOUDLY if the test never ran — that's the silent-green failure mode where `TEST_RUNNER_BB_RUN_LATENCY_PROBE` propagation breaks. Real-latency CI signal therefore depends on adding a self-hosted runner with an attached display (deferred); until then, the test ensures the path EXISTS and runs locally on a dev machine, while CI gets the format-pin. **Manual measurement remains available via `scripts/run-with-probe.sh`** for local pre-release verification: launches a signed Debug Blackbird with `BB_LATENCY_PROBE=1`, streams the unified-log `latency` category. Type continuously for ~60s to fill the 500-sample ring; the resulting `latency n=500 p50=… p99=… p999=… max=…` line is the authoritative measurement. Connor runs this locally before tagging each release; a regression vs. the 6 ms p50 / 20 ms p99 baseline blocks the cut. p999 + max thresholds are not yet gated — pending a few baseline runs of real-world data from both the nightly windowed test and manual sessions.

## Deferred Audit Items (post-2026-04-29 campaign)

The 75-commit / 11-batch audit-fix campaign closed in commit `1050eee`. The
items below were intentionally scoped out of that campaign — either the
fix surface is too invasive for the campaign's incremental shape, or the
test seam for non-vacuous coverage doesn't exist yet. Tracked here so
they don't fall off the radar.

- **R1 — telemetry routing for one-shot warnings.** The campaign added
  one-shot Logger and `OSAllocatedUnfairLock<Bool>` warnings (M-15,
  L-17, M-17, dim clamp, OSC 7 reject classes, MetalRenderer.init paths,
  PTY SIGKILL rc/errno, watchdog clamp) across many code paths. These
  currently land in `os_log` only — no in-app surface, no opt-in
  telemetry pipe. A unified collector that an opt-in user could ship
  to `dist/` for triage would close the loop, but the design (privacy
  posture, opt-in affordance, retention) is its own track.
- **R3 #5 — `BatchCloseToken`.** The window-close batching path uses
  ad-hoc Bool flags; a typed token (struct with explicit lifecycle) would
  make the batch boundary discoverable and testable. Quick refactor;
  the `makeForTesting(stubSession:)` seam it needed now exists.
- **R3 #7 — titleObserver KVO precondition.** The
  `NSWindow.title` KVO observer relies on the observer being installed
  before the first `setTitle:` fires; a precondition tripwire on observer
  presence would make the contract explicit. Today the contract holds
  by construction (observer is installed in init), but a future
  refactor that delays observer install could regress silently.
- **M-8 — `BBTerm.owningQueue`.** The FFI contract requires every
  `bb_term_*` call to happen on the same thread/queue that drives
  `bb_term_input`. Production paths satisfy this via
  `coreQueue.sync` discipline; a runtime check needs an `owningQueue`
  field on BBTerm and `dispatchPrecondition(.onQueue(owningQueue))` at
  every entry point. Deferred because the queue's worker pthread isn't
  a stable identity (GCD's `dispatch_sync` optimisation can borrow the
  calling thread); enforcement lives in `TerminalSession`'s
  dispatchPrecondition tripwires (M-12) for now. Resolution path:
  thread `owningQueue: DispatchQueue` through BBTerm's init.

## v0.4 pre-release audit follow-ups (2026-06-21)

Non-blocking residuals surfaced by the 6-dimension adversarial pre-release
audit of PR #18. None gate v0.4 (the audit verdict was SHIP, zero confirmed
blockers); logged here so the triaged backlog stays honest.

- **IME drops an Option+letter Meta chord during an active CJK preedit.**
  `TerminalView`'s `isOptionMetaChord` fast-path bypasses the IME so
  `optionIsMeta` chords reach the encoder, but when a CJK marked-text
  (preedit) composition is already in flight, the chord is swallowed by the
  composition instead of emitting `ESC`+letter. Narrow edge (Meta mode +
  mid-composition); NOT byte-corruption — it's a dropped chord, and the
  common Meta-mode-without-IME path is unaffected. Fix would route the chord
  ahead of the marked-text commit; deferred as low.
- **Rapid double-⌘G during live output can lose the find cursor anchor.**
  Two `findNext` invocations landing within the same live-output snapshot
  refresh window can race the anchor rotation so the second advance resumes
  from a stale match index (cosmetic: the selection jumps to an unexpected
  match, no data loss). The single-advance and idle-buffer paths are covered
  by the F-S5/find fixes already in this PR; the double-tap-during-scroll
  ordering is the residual. Low UX nit.
- **`resolveSheetParent` final fallback can theoretically return a
  non-selected-tab window.** The Sparkle sheet-parent resolver targets
  `keyWindow.tabGroup?.selectedWindow` (the fix for the "popup jumps to tab
  1" bug); its last-resort fallback, reached only when there is no key/main
  window and no terminal tab group at all, could in principle pick a
  non-selected window. Documented as unreachable in practice (a sheet
  presents only when a terminal window exists). Consider tightening the
  fallback or adding an assert; low residual.
- **Vendored-crate drift detection (tooling follow-up).** `vendor/vte` (and
  the pre-existing `vendor/alacritty_terminal`) are full-source vendored
  forks carrying a small set of intended deviations. The pre-release audit
  verified `vendor/vte` byte-for-byte against the sha256-pinned upstream
  0.15.0 tarball by hand. Add a `scripts/` check (run in CI on dep bumps)
  that re-diffs each vendored crate against its pinned upstream and asserts
  only the known deviations are present, so future drift is caught
  automatically rather than by manual audit. Deferred to its own PR
  (a network-fetching gate needs its own flake-proofing — not rushed into
  the release commit).

## Per-tab text size — deliberately deferred residuals (2026-07-13, issue #28)

The per-tab/per-window text-size batch was reviewed by a 30-agent pass
(25 lenses → 3-way adversarial verification → 5-judge panel; verdict:
unanimous approve, zero confirmed serious findings). These medium/low
residuals were judged non-blocking and are logged so the backlog stays
honest.

- **Native tab-group members can carry inconsistent `contentMinSize`.**
  `applyEffectiveFont` sets each window's `contentMinSize` from its own
  view's cell metrics (the 20-col/4-row readability floor). With per-tab
  sizes, a group can hold tab A at override 32 (large minimum) and tab B
  at 9 (small minimum) while sharing one window frame: resizing the group
  with B selected is constrained only by B's minimum, so selecting A can
  present it below the floor its own apply just installed. Grid math is
  safe (`grid(forPixelSize:)` floors cols/rows at 1 and
  `propagateResize` UInt16-clamps); only
  the readability guarantee is voided for large-override tabs in
  mixed-size groups. Fix would compute a group-max minimum on selection;
  deferred until someone actually hits it.
- **Failed-apply window: per-view steps anchor to the model, not the
  rendered size, and there is no retry backoff.** When an atlas rebuild
  fails (GPU memory pressure — the only failure path), the view keeps its
  old rendered size while `effectiveFontSize` reflects the target; the
  Preferences sink retries on every later emission (by design — the
  latch fix), including emissions from unrelated prefs, with no backoff.
  During that rare window a ⌘+/⌘− step computes from the model value, so
  the rendered size can jump more than one point (or, degenerately, ⌘−
  can land larger than the stale rendered size), and ⌘0 with no override
  is a no-op rather than a manual retry. All states remain internally
  consistent (override ↔ metrics never disagree — rollback guarantees
  it) and any later pref write self-heals. Hardening candidates if the
  window ever proves reachable in practice: retry budget/backoff in the
  sink, and an unconditional `applyEffectiveFont()` in `resetFontSize`.

## Rendering smoothness — deferred items from the 2026-09-15 audit

The macOS 27 readiness pass (v0.9.0) fixed the audit's top findings: user
actions waiting behind queued PTY parsing, resize presents not tied to the
CATransaction, per-event trackpad rounding, blink invalidating the whole
row cache, and the un-occlude stretched frame. These are the residuals, with
the reason each was left:

- **Cursor blink keeps the display link at the panel's native rate.** The
  idle throttle drops to 10 fps after 120 consecutive skipped frames; with
  blink on a frame is encoded every 0.53 s (< 1 s at 120 Hz), so the
  counter never reaches the threshold. Cost is a 120 Hz wakeup + FrameKey
  compare per tick on an idle terminal, not smoothness. Fix would be a
  2 Hz blink timer that calls `draw()` while the link runs at the idle
  rate; deferred until the display link is owned by the view (below).
- **Pinch-to-zoom / ⌘± rebuild the glyph atlas synchronously per step**
  (`MetalRenderer.reconfigure`: new texture, CPU zero-fill, prewarm, full
  row-cache invalidation, a coalesced column reflow + SIGWINCH). Several
  steps per gesture → a visibly stepped zoom. Fix is an LRU of 2–4 atlases
  keyed by (font, size, scale) plus one apply per display-link tick.
- **Every scroll step is a full row rebuild** because `displayOffset` sits
  in the row CacheKey. ~1–3 ms per frame at 300×100 on Apple silicon, well
  inside the 8.3 ms budget; a viewport-relative cache would remove it.
- **The frame loop is MTKView's internal display link** (CVDisplayLink
  underneath, deprecated since macOS 15; MTKView itself is not). Rate
  control is an integer divisor, `isPaused`/rate-change semantics are
  opaque, and whether the link retargets when a window moves between a
  60 Hz and a 120 Hz display is not verifiable from source (the DEBUG fps
  log is the sensor). `NSView.displayLink(target:selector:)` (macOS 14+)
  or `CAMetalDisplayLink` would give deterministic pacing and a
  `preferredFrameRateRange`; not adopted here because the 3-drawable pool
  + MTKView loop is what unlocked steady 120 Hz on ProMotion and a swap
  needs a hands-on ProMotion measurement, not just CI.

## Prompt-mark positions — residuals of the parse-time stamp

The core stamps each OSC 133;A mark with the cursor row and lines-scrolled
counter as they stand when the mark is parsed (`BBEvent.cursor_row` /
`lines_scrolled`), so ⌘⇧↑ / ⌘⇧↓ stay exact for bursts of prompts. Two residuals:

- **Several prompts inside ONE DEC 2026 synchronized update share a
  position.** While an update is open the grid only buffers, so the core
  holds the marks and stamps them as soon as the update is replayed
  (`input.rs::advance_grid`). That is exact for a prompt that is the last
  thing in its update, and for prompts in separate updates, but vte replays
  a buffer in one call, so N prompts (or output after a prompt) inside the
  same BSU/ESU pair all read the grid after the replay. Shells wrap one
  prompt per update; a recorded session replayed inside a single update is
  the only realistic trigger. Fix would need a replay hook in `vendor/vte`.
- **zsh marks can sit one row above the prompt after output with no
  trailing newline.** `osc133.zsh` emits `A` from `precmd`, which runs before
  `PROMPT_SP` moves the prompt to the next row, so the stamp is the last
  output line.
  Cosmetic (the prompt is the row below the jump target); emitting `A` from
  the prompt string instead would move it but risks the PROMPT_SUBST issue
  the B-mark already works around.
