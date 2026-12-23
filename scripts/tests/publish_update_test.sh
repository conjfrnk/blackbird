#!/usr/bin/env bash
#
# Hermetic tests for scripts/publish-update.sh.
#
# Findings cross-ref:
#   - F-S8-025: `bash scripts/make-appcast.sh --full > website/appcast.xml`
#     is non-atomic. If make-appcast.sh exits non-zero mid-stream, the
#     existing appcast.xml is truncated to whatever bytes were emitted
#     before the crash. Test asserts: with a known-good appcast.xml in
#     place and a make-appcast.sh stub that prints the channel header
#     then dies, website/appcast.xml MUST NOT be truncated — i.e. it
#     stays equal to the pre-existing valid file (because the publish
#     script either uses a tmp + rename pattern, or the test FAILS as a
#     regression-guard for the fix).
#   - F-S8-003: version-arg validation. Run with malformed semver,
#     assert exit non-zero before any side effects.
#
# Strategy: we don't run the real publish-update.sh end-to-end (that
# requires `gh`, network, sign_update, aws). Instead, we exercise the
# specific code path of interest by stubbing every external command on
# PATH. publish-update.sh checks `gh release view`, downloads with curl,
# calls make-appcast.sh, calls git, calls website/deploy.sh — all
# stubbable.
#
# IMPORTANT: this test runs publish-update.sh in a fully isolated tmp
# directory. We do not push to origin, do not invoke gh, do not curl
# real GitHub.

set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

test_start "publish_update_test.sh"

# Build a fixture directory that mimics enough of the Blackbird repo
# layout to let publish-update.sh think it's working in-tree. PATH gets
# all external commands stubbed.
mk_publish_fixture() {
    local root="$1" mode="$2"
    mkdir -p "$root/scripts" "$root/website" "$root/dist" "$root/stub-bin"

    # Copy real script under test.
    cp "$BB_REPO_ROOT/scripts/publish-update.sh" "$root/scripts/publish-update.sh"
    # publish-update.sh renders the release-notes page the appcast links
    # from CHANGELOG.md via these two helpers (real copies, not stubs).
    cp "$BB_REPO_ROOT/scripts/changelog-section.sh" "$root/scripts/changelog-section.sh"
    cp "$BB_REPO_ROOT/scripts/render-release-notes.sh" "$root/scripts/render-release-notes.sh"
    chmod +x "$root/scripts/publish-update.sh" \
        "$root/scripts/changelog-section.sh" "$root/scripts/render-release-notes.sh"
    cat >"$root/CHANGELOG.md" <<'MD'
# Changelog

## [0.2.0] - 2026-01-01

### Added
- fixture release
MD

    # Pre-existing valid appcast.xml — the file we DO NOT want truncated.
    cat >"$root/website/appcast.xml" <<'XML'
<?xml version="1.0" standalone="yes"?>
<rss version="2.0">
  <channel>
    <title>Blackbird</title>
    <description>Pre-existing known-good appcast — must survive failed publish.</description>
  </channel>
</rss>
XML
    # A sentinel marker we'll grep for after the run.
    echo "<!-- SENTINEL_GOOD_APPCAST_DO_NOT_TRUNCATE -->" >> "$root/website/appcast.xml"

    # Minimal project.yml committed at the tag: publish-update.sh
    # reconciles the feed's <sparkle:version> against
    # `git show <tag>:project.yml`'s CFBundleVersion. The stub
    # make-appcast (below) and the stub hdiutil plist both use 42.
    cat >"$root/project.yml" <<'YAML'
name: Blackbird
settings:
  CFBundleShortVersionString: "0.2.0"
  CFBundleVersion: "42"
YAML

    # website/deploy.sh stub — no S3, no CloudFront.
    cat >"$root/website/deploy.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "stub deploy.sh ran for $(pwd)"
exit 0
STUB
    chmod +x "$root/website/deploy.sh"

    # codesign / spctl / xcrun stubs — pass by default so the new
    # verify_dmg block (audit SEC-003) doesn't false-fail every test.
    # Individual cases override these to simulate rejection.
    cat >"$root/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
# Default-pass stub. Mimics `codesign --verify --strict --verbose=2`.
exit 0
STUB
    chmod +x "$root/stub-bin/codesign"

    cat >"$root/stub-bin/spctl" <<'STUB'
#!/usr/bin/env bash
# Default-pass stub. Emits the `source=` and `origin=` lines
# publish-update.sh greps for. Team ID matches the pinned F2B95Q4CT8.
cat <<'EOF'
/path/to/Blackbird.dmg: accepted
source=Notarized Developer ID
origin=Developer ID Application: Connor Frank (F2B95Q4CT8)
EOF
exit 0
STUB
    chmod +x "$root/stub-bin/spctl"

    cat >"$root/stub-bin/xcrun" <<'STUB'
#!/usr/bin/env bash
# Default-pass stub for `xcrun stapler validate`.
if [[ "${1:-}" == "stapler" && "${2:-}" == "validate" ]]; then
    echo "stub xcrun: stapler validate ok"
    exit 0
fi
exit 0
STUB
    chmod +x "$root/stub-bin/xcrun"

    # gh stub — claim the release exists with the expected DMG.
    cat >"$root/stub-bin/gh" <<STUB
#!/usr/bin/env bash
case "\${1:-}\${2:-}" in
    "release""view")
        if [[ "\${4:-}" == "--json" ]]; then
            # asset listing with the expected DMG name
            printf '%s\n' "Blackbird-\${TAG_VERSION:-MISSING}.dmg"
            [[ -n "\${NO_SYMBOLS:-}" ]] || printf '%s\n' "Blackbird-\${TAG_VERSION:-MISSING}-dSYMs.zip"
        fi
        exit 0
        ;;
esac
exit 0
STUB
    chmod +x "$root/stub-bin/gh"

    # curl stub — write a fake DMG of plausible size to the destination.
    # Accept -fsSL -o <dest> <url>. Only success path is exercised here.
    cat >"$root/stub-bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
DEST=""
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-o" ]]; then DEST="$arg"; fi
    prev="$arg"
done
if [[ -z "$DEST" ]]; then
    echo "stub curl: no -o destination" >&2
    exit 1
fi
# Write a non-empty placeholder so the -s test passes.
printf 'fake dmg bytes for tests\n' > "$DEST"
exit 0
STUB
    chmod +x "$root/stub-bin/curl"

    # shasum stub — point at real shasum, no need to fake.
    # wc / awk are real.

    # Make-appcast stub. Behavior depends on $mode:
    #   "ok"     — writes a complete valid appcast snippet.
    #   "crash"  — emits the channel header to stdout then exits non-zero.
    #              This is the F-S8-025 trigger.
    if [[ "$mode" == "crash" ]]; then
        cat >"$root/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
# Print only the header, then crash. Mimics sign_update failing
# mid-pipeline.
cat <<'XML'
<?xml version="1.0" standalone="yes"?>
<rss version="2.0">
  <channel>
    <title>Blackbird</title>
XML
echo "make-appcast.sh: simulated sign_update failure" >&2
exit 1
STUB
    else
        # The "ok" stub mimics the real make-appcast.sh contract closely
        # enough for publish-update.sh's post-generation cross-check
        # (audit S2-009/S4-001): the enclosure URL and shortVersionString
        # must come from the DMG publish-update.sh verified. Requiring
        # APPCAST_DMG here doubles as a regression guard — if a future
        # edit drops the APPCAST_DMG pin from publish-update.sh, every
        # happy-path case in this file fails loudly.
        cat >"$root/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
if [[ -z "${APPCAST_DMG:-}" ]]; then
    echo "stub make-appcast.sh: APPCAST_DMG not set — publish-update.sh must pin the verified DMG (audit S2-009)" >&2
    exit 1
fi
DMG_NAME="$(basename "$APPCAST_DMG")"
VERSION="$(echo "$DMG_NAME" | sed -E 's/^Blackbird-(.*)\.dmg$/\1/')"
cat <<XML
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Blackbird</title>
    <description>fixture full appcast</description>
    <item>
      <title>Version ${VERSION}</title>
      <sparkle:version>42</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <enclosure url="${APPCAST_BASE_URL%/}/${DMG_NAME}"
                 type="application/x-apple-diskimage" />
    </item>
  </channel>
</rss>
XML
exit 0
STUB
    fi
    chmod +x "$root/scripts/make-appcast.sh"

    # Init git repo so the script's `git add` / `git commit` / `git push`
    # paths have a real repo to operate on.
    mk_git_fixture "$root"
    # Track the pre-existing appcast (and the fixture project.yml the
    # sparkle:version reconciliation reads via `git show <tag>:…`) so
    # the tag below carries both.
    # publish-update.sh refuses to run without the Homebrew cask (a silently
    # missing cask stranded installs for twelve releases); seed a minimal
    # one so the happy paths exercise the bump.
    mkdir -p "$root/packaging/homebrew"
    if [[ ! -f "$root/packaging/homebrew/blackbird.rb" ]]; then
        cat >"$root/packaging/homebrew/blackbird.rb" <<'RB'
cask "blackbird" do
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  app "Blackbird.app"
end
RB
    fi
    (cd "$root" && git add website/appcast.xml project.yml packaging/homebrew/blackbird.rb \
        && git -c commit.gpgsign=false commit -q -m "seed appcast")
    # Tag the seed commit as v0.2.0 — the version every test case in
    # this file passes to publish-update.sh. The script's deterministic
    # pubDate code path reads `git log -1 --format=%ct "$TAG"` and would
    # fail without a tag in the fixture's repo.
    (cd "$root" && git tag v0.2.0)
}

run_publish_update() {
    local fixture="$1" version="$2" log="$3"
    if [[ "$fixture" == "$BB_REPO_ROOT" || "$fixture" == "$BB_REPO_ROOT"/* ]]; then
        echo "fatal: fixture path leaks into real repo: $fixture" >&2
        return 99
    fi
    local rc=0
    (
        cd "$fixture"
        export PATH="$fixture/stub-bin:$PATH"
        # Communicate the expected DMG version to the gh stub.
        export TAG_VERSION="$version"
        bash "$fixture/scripts/publish-update.sh" "$version"
    ) >"$log" 2>&1 || rc=$?
    echo "$rc"
}

# ---------------------------------------------------------------------------
# CASE 1 — F-S8-025: make-appcast crashes mid-stream → website/appcast.xml
# MUST NOT be truncated.
# ---------------------------------------------------------------------------

case_atomic_appcast() {
    local tmp; tmp="$(mk_tmp bb-pub-1)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "crash"

    local before_sha
    before_sha="$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    # Script SHOULD fail (make-appcast crashed). What we actually care
    # about is the on-disk appcast post-crash.
    if [[ "$rc" == "0" ]]; then
        fail "publish-update.sh exited 0 despite make-appcast crash (rc=$rc)"
    else
        pass "publish-update.sh propagates make-appcast failure (rc=$rc)"
    fi

    # The atomic-write contract: appcast.xml on disk should be EITHER
    # the original sentinel-bearing file OR a complete valid replacement.
    # It must NOT be a half-written truncated XML.
    if grep -q "SENTINEL_GOOD_APPCAST_DO_NOT_TRUNCATE" "$tmp/website/appcast.xml"; then
        pass "F-S8-025: pre-existing appcast.xml survived the crash (atomic write)"
    elif grep -q "</rss>" "$tmp/website/appcast.xml"; then
        # Theoretical: a complete rewrite happened. Acceptable if the
        # file is a complete valid XML. Verify with python.
        if python3 -c "import xml.etree.ElementTree as E; E.parse('$tmp/website/appcast.xml')" 2>/dev/null; then
            pass "F-S8-025: appcast.xml replaced atomically with valid XML"
        else
            fail "F-S8-025: appcast.xml replaced but is not valid XML"
        fi
    else
        fail "F-S8-025: appcast.xml truncated mid-write — non-atomic publish"
        echo "      contents on disk:" >&2
        head -10 "$tmp/website/appcast.xml" | sed 's/^/      | /' >&2
    fi

    # Whatever happened, the file must still parse as XML. Truncated
    # XML would fail this.
    if python3 -c "import xml.etree.ElementTree as E; E.parse('$tmp/website/appcast.xml')" 2>/dev/null; then
        pass "appcast.xml on disk is valid XML"
    else
        fail "appcast.xml on disk is not valid XML"
    fi

    # Also: the test sentinel SHA, if unchanged, asserts the file is
    # byte-identical to the pre-existing one (atomic-write didn't even
    # trigger the rename). Either before==after or the file is a full
    # valid replacement; both are atomic outcomes.
    local after_sha
    after_sha="$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')"
    echo "    info: appcast.xml sha256 before=$before_sha after=$after_sha"

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 2 — F-S8-003: malformed version arg should be rejected fast.
# This is currently NOT enforced in publish-update.sh (cut-release.sh
# has the regex, publish-update.sh doesn't). This is a regression-guard
# for the fix; expected to FAIL until publish-update.sh adds the regex
# check.
# ---------------------------------------------------------------------------

case_arg_validation() {
    local tmp; tmp="$(mk_tmp bb-pub-2)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" "0.2 .0; rm -rf /" "$log")"

    # Whatever the script does, the side effects MUST be bounded.
    # Specifically: the appcast.xml on disk must remain valid, and
    # `dist/` must not contain a curl'd DMG with the malformed name.
    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh refuses malformed version arg (rc=$rc)"
    else
        fail "F-S8-003: publish-update.sh accepted malformed version arg"
        head -10 "$log" | sed 's/^/      | /' >&2
    fi

    # Even on accepted-but-failed flow, the working tree should not
    # have a truncated appcast.
    if python3 -c "import xml.etree.ElementTree as E; E.parse('$tmp/website/appcast.xml')" 2>/dev/null; then
        pass "appcast.xml remains valid XML after rejected/failed run"
    else
        fail "appcast.xml is not valid XML after rejected version run"
    fi
    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 3 — push-failure ordering: if `git push origin main` fails, the
# script MUST NOT proceed to the S3 deploy. Per F-S8-017 the cleanup is
# left to the operator, but the ordering invariant itself is what we
# pin here.
# ---------------------------------------------------------------------------

case_push_then_deploy() {
    local tmp; tmp="$(mk_tmp bb-pub-3)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # Wrap git so `git push` always fails (other subcommands pass
    # through to the real git).
    local real_git; real_git="$(command -v git)"
    cat >"$tmp/stub-bin/git" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == "push" ]]; then
    echo "fake git push: rejected non-fast-forward" >&2
    exit 1
fi
exec "$real_git" "\$@"
STUB
    chmod +x "$tmp/stub-bin/git"

    # Replace deploy.sh with a tripwire — if it ever runs, the test fails.
    cat >"$tmp/website/deploy.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: deploy.sh ran despite git push failure" >&2
exit 0
STUB
    chmod +x "$tmp/website/deploy.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh exits non-zero on git push failure (rc=$rc)"
    else
        fail "publish-update.sh exited 0 despite git push failure"
    fi

    # The tripwire must NOT have fired — S3 deploy must come after a
    # successful push.
    if grep -q "TRIPWIRE: deploy.sh ran" "$log"; then
        fail "F-S8 ordering: deploy.sh ran after git push failure"
    else
        pass "F-S8 ordering: deploy.sh did NOT run after git push failure"
    fi
    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 4 — SEC-003 / F-S8-004: spctl rejects DMG → publish aborts before
# signing it into the appcast. The whole point of the verify chain is to
# stop here, before sign_update / make-appcast touches the EdDSA key.
# ---------------------------------------------------------------------------

case_verify_spctl_reject() {
    local tmp; tmp="$(mk_tmp bb-pub-4)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # Replace spctl with a rejecting stub.
    cat >"$tmp/stub-bin/spctl" <<'STUB'
#!/usr/bin/env bash
echo "/path/to/Blackbird.dmg: rejected" >&2
echo "source=no usable signature" >&2
exit 3
STUB
    chmod +x "$tmp/stub-bin/spctl"

    # Tripwire: replace make-appcast.sh with a guard that aborts the
    # whole test if the script reached the signing stage despite spctl
    # rejecting. The verify gate must short-circuit before this fires.
    cat >"$tmp/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: make-appcast ran despite spctl reject" >&2
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh aborts on spctl reject (rc=$rc)"
    else
        fail "SEC-003: publish-update.sh exited 0 despite spctl reject"
    fi

    if grep -q "TRIPWIRE: make-appcast ran" "$log"; then
        fail "SEC-003: make-appcast.sh ran after spctl rejected DMG"
    else
        pass "SEC-003: signing did NOT run after spctl rejected DMG"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 5 — SEC-003: spctl reports a DIFFERENT Team ID in origin=.
# Notarization passes (source=Notarized Developer ID) but the DMG was
# signed by some other Apple Developer account. The Team ID pin must
# catch this.
# ---------------------------------------------------------------------------

case_verify_wrong_team_id() {
    local tmp; tmp="$(mk_tmp bb-pub-5)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # spctl stub that "accepts" but reports a different team.
    cat >"$tmp/stub-bin/spctl" <<'STUB'
#!/usr/bin/env bash
cat <<'EOF'
/path/to/Blackbird.dmg: accepted
source=Notarized Developer ID
origin=Developer ID Application: Bad Actor (XXXXXXXXXX)
EOF
exit 0
STUB
    chmod +x "$tmp/stub-bin/spctl"

    cat >"$tmp/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: make-appcast ran despite wrong Team ID" >&2
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh aborts on wrong Team ID (rc=$rc)"
    else
        fail "SEC-003: publish-update.sh accepted DMG signed by wrong team"
    fi

    if grep -q "TRIPWIRE: make-appcast ran" "$log"; then
        fail "SEC-003: make-appcast.sh ran with wrong-Team-ID DMG"
    else
        pass "SEC-003: signing did NOT run with wrong-Team-ID DMG"
    fi

    # Diagnostic should mention the expected team for operator
    # debugging — without this an operator hits a verify failure with
    # no clue what Team ID was wrong.
    if grep -q "F2B95Q4CT8" "$log"; then
        pass "diagnostic mentions the expected Team ID"
    else
        fail "diagnostic should mention expected Team ID for debugging"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 6 — SEC-003: stapler validate fails. spctl is happy but the
# notarization ticket isn't actually stapled (a corruption-after-
# notarization scenario). Must abort before signing.
# ---------------------------------------------------------------------------

case_verify_stapler_reject() {
    local tmp; tmp="$(mk_tmp bb-pub-6)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    cat >"$tmp/stub-bin/xcrun" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "stapler" && "${2:-}" == "validate" ]]; then
    echo "Processing: /path/to/Blackbird.dmg" >&2
    echo "Could not validate ticket. CloudKit response error" >&2
    exit 65
fi
exit 0
STUB
    chmod +x "$tmp/stub-bin/xcrun"

    cat >"$tmp/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: make-appcast ran despite stapler reject" >&2
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh aborts on stapler failure (rc=$rc)"
    else
        fail "SEC-003: publish-update.sh exited 0 despite stapler failure"
    fi

    if grep -q "TRIPWIRE: make-appcast ran" "$log"; then
        fail "SEC-003: make-appcast.sh ran after stapler rejected DMG"
    else
        pass "SEC-003: signing did NOT run after stapler rejected DMG"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 7 — SEC-003: spctl output is missing source=/origin= anchors
# entirely. This means Apple changed the spctl format. Operator must
# get a clear "format changed, verify manually" message rather than a
# misleading "Team ID mismatch."
# ---------------------------------------------------------------------------

case_verify_format_change() {
    local tmp; tmp="$(mk_tmp bb-pub-7)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    cat >"$tmp/stub-bin/spctl" <<'STUB'
#!/usr/bin/env bash
# Simulate a future spctl that drops source=/origin= for some new format.
echo "/path/to/Blackbird.dmg: accepted"
echo "verdict: legitimate"
echo "team: F2B95Q4CT8"
exit 0
STUB
    chmod +x "$tmp/stub-bin/spctl"

    cat >"$tmp/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: make-appcast ran despite format change" >&2
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "publish-update.sh aborts on missing spctl anchors (rc=$rc)"
    else
        fail "SEC-003: publish-update.sh accepted spctl with no anchors"
    fi

    if grep -q "TRIPWIRE: make-appcast ran" "$log"; then
        fail "SEC-003: signing ran despite missing spctl anchors"
    else
        pass "SEC-003: signing did NOT run with missing spctl anchors"
    fi

    # Diagnostic should clearly say the format may have changed —
    # operator should not be sent on a wild Team ID chase.
    if grep -q "format may have changed" "$log"; then
        pass "diagnostic distinguishes format-change from Team ID mismatch"
    else
        fail "diagnostic should mention format change, not just bare Team ID error"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 8 — M-21 / MS-5: the JSON-LD `softwareVersion` slot in
# website/index.html must be rewritten on every publish. Through v0.1.15
# this slot was silently stale because the old STRAY check only matched
# `v[X.Y.Z]` tokens. The fix adds a third sed targeting
# `"softwareVersion": "..."` plus a separate STRAY scan anchored on the
# JSON-LD field name.
#
# Seed an index.html containing a stale softwareVersion (0.1.15) plus the
# two existing anchors, run publish-update.sh successfully through to the
# index.html rewrite step, and assert the slot now reads the new VERSION.
# We don't need the script to make it all the way to git push — the
# rewrite happens before that, and a later-step failure just means the
# git stub never gets exercised. We assert on the on-disk file.
# ---------------------------------------------------------------------------

case_jsonld_softwareversion_rewritten() {
    local tmp; tmp="$(mk_tmp bb-pub-8)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # The default codesign stub is a bare `exit 0` — verify_dmg's
    # `TeamIdentifier=${TEAM_ID}` grep would fail before we ever reach
    # the index.html rewrite. Replace with a stub that emits the matching
    # Team ID so verify_dmg passes and the script proceeds.
    cat >"$tmp/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
mode=""
for arg in "$@"; do
    case "$arg" in
        --display) mode="display" ;;
        --verify) mode="verify" ;;
    esac
done
case "$mode" in
    display)
        cat <<'EOF'
Executable=/path/to/Blackbird.dmg
Format=disk image
TeamIdentifier=F2B95Q4CT8
EOF
        ;;
    *) ;;
esac
exit 0
STUB
    chmod +x "$tmp/stub-bin/codesign"

    # Seed a minimal index.html with all three version-bearing strings.
    # The softwareVersion is the old (stale) value; the other two are
    # also stale, just to make sure the test exercises every sed.
    cat >"$tmp/website/index.html" <<'HTML'
<!doctype html>
<html lang="en">
  <head>
    <script type="application/ld+json">
      {
        "@context": "https://schema.org",
        "@type": "SoftwareApplication",
        "softwareVersion": "0.1.15",
        "operatingSystem": "macOS 14.0"
      }
    </script>
  </head>
  <body>
    <div class="reqs">Requires macOS 14 or later · Apple Silicon and Intel · v0.1.15</div>
    <div class="row dim">   Compiling blackbird_core v0.1.15</div>
  </body>
</html>
HTML

    # Re-stage the seeded index.html so the script's `git add` /
    # `git diff --cached` ordering works on the fresh content.
    (cd "$tmp" && git add website/index.html \
        && git -c commit.gpgsign=false commit -q -m "seed index.html")

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"
    # The push step in this fixture targets a real local bare-repo origin,
    # so the script may exit 0 here. Either way, what we care about is the
    # state of website/index.html on disk.
    echo "    info: publish-update rc=$rc"

    # Three assertions — each version slot must have been rewritten.
    if grep -qE '"softwareVersion": "0\.2\.0"' "$tmp/website/index.html"; then
        pass "M-21: JSON-LD softwareVersion slot rewritten to 0.2.0"
    else
        fail "M-21: JSON-LD softwareVersion slot still stale"
        grep -n softwareVersion "$tmp/website/index.html" | sed 's/^/      | /' >&2
    fi
    if grep -q "Apple Silicon and Intel · v0.2.0" "$tmp/website/index.html"; then
        pass "download sub-line rewritten"
    else
        fail "download sub-line not rewritten"
    fi
    if grep -q "blackbird_core v0.2.0" "$tmp/website/index.html"; then
        pass "terminal mockup rewritten"
    else
        fail "terminal mockup not rewritten"
    fi

    # Sanity: the old stale value must not survive anywhere in the file.
    if grep -q "0.1.15" "$tmp/website/index.html"; then
        fail "M-21: stale 0.1.15 token survived the rewrite"
        grep -n "0.1.15" "$tmp/website/index.html" | sed 's/^/      | /' >&2
    else
        pass "no stale 0.1.15 tokens remain in index.html"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 9 — M-21 STRAY-check regression-guard: if the JSON-LD field name
# ever moves (e.g. someone renames it to `softwareVersionString` or wraps
# it in a different shape) so the third sed silently misses, the new
# STRAY_SOFTWARE_VERSION check must catch the residue. Seed an index.html
# whose softwareVersion field uses a DIFFERENT key the sed pattern won't
# touch, and assert the script exits non-zero with the diagnostic message.
# ---------------------------------------------------------------------------

case_jsonld_softwareversion_stray_guard() {
    local tmp; tmp="$(mk_tmp bb-pub-9)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # Same Team ID stub as case 8 — verify_dmg must pass to reach the
    # rewrite + STRAY-check.
    cat >"$tmp/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
mode=""
for arg in "$@"; do
    case "$arg" in
        --display) mode="display" ;;
    esac
done
case "$mode" in
    display)
        cat <<'EOF'
Executable=/path/to/Blackbird.dmg
TeamIdentifier=F2B95Q4CT8
EOF
        ;;
esac
exit 0
STUB
    chmod +x "$tmp/stub-bin/codesign"

    # Seed an index.html whose softwareVersion appears under a NORMAL
    # key (so the sed touches it) AND under a SECOND copy with a stale
    # value the sed-anchor will rewrite, but ALSO with an unprefixed
    # 0.1.15 in a place that doesn't carry the JSON-LD anchor — to
    # exercise the STRAY scan correctly we need the JSON-LD pattern itself
    # to leave a stale entry. Construct a doubled JSON-LD slot: the sed
    # `s|...|...|` (without /g) only rewrites the first match per line.
    # Putting both on the same line bypasses the second.
    cat >"$tmp/website/index.html" <<'HTML'
<!doctype html>
<html><head>
<script type="application/ld+json">
{"softwareVersion": "0.1.15", "extra": "softwareVersion": "0.1.15"}
</script>
</head>
<body>
<div class="reqs">Requires macOS 14 or later · Apple Silicon and Intel · v0.1.15</div>
<div class="row dim">Compiling blackbird_core v0.1.15</div>
</body></html>
HTML

    (cd "$tmp" && git add website/index.html \
        && git -c commit.gpgsign=false commit -q -m "seed doubled-slot index.html")

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    # The double-slot trick leaves a stale `"softwareVersion": "0.1.15"`
    # behind after the sed runs (sed's default is to replace only the
    # first match per line). The STRAY_SOFTWARE_VERSION scan must catch
    # this and exit non-zero with the JSON-LD diagnostic.
    if [[ "$rc" != "0" ]]; then
        pass "M-21: STRAY check catches missed JSON-LD softwareVersion (rc=$rc)"
    else
        fail "M-21: STRAY check did NOT catch missed JSON-LD softwareVersion"
        head -30 "$log" | sed 's/^/      | /' >&2
    fi

    if grep -q "JSON-LD softwareVersion slot is stale" "$log"; then
        pass "M-21: diagnostic identifies the JSON-LD slot specifically"
    else
        fail "M-21: STRAY-check diagnostic missing"
        tail -20 "$log" | sed 's/^/      | /' >&2
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 10 — M10: STRAY check uses anchored / whole-line match so a
# prerelease token of the same MAJOR.MINOR.PATCH (e.g. "v0.2.0-rc.1") is
# NOT swallowed when VERSION=0.2.0. With the old `grep -Fv "v${VERSION}"`
# substring filter, "v0.2.0-rc.1" contains "v0.2.0" and gets dropped from
# the STRAY set, hiding stale prerelease residue. Seed an index.html with
# all three sed-anchor sites already at v0.2.0 (so the seds find nothing
# to rewrite) plus a stale "v0.2.0-rc.1" token in an HTML comment that no
# anchor touches. Run publish-update.sh; the STRAY scan must catch the
# prerelease residue and exit non-zero.
# ---------------------------------------------------------------------------
case_stray_check_prerelease_substring() {
    local tmp; tmp="$(mk_tmp bb-pub-10)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    cat >"$tmp/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
mode=""
for arg in "$@"; do
    case "$arg" in
        --display) mode="display" ;;
    esac
done
case "$mode" in
    display)
        cat <<'EOF'
Executable=/path/to/Blackbird.dmg
TeamIdentifier=F2B95Q4CT8
EOF
        ;;
esac
exit 0
STUB
    chmod +x "$tmp/stub-bin/codesign"

    cat >"$tmp/website/index.html" <<'HTML'
<!doctype html>
<html><head>
<!-- prior beta link: v0.2.0-rc.1 -->
<script type="application/ld+json">
{"softwareVersion": "0.2.0"}
</script>
</head>
<body>
<div class="reqs">Apple Silicon and Intel · v0.2.0</div>
<div class="row dim">Compiling blackbird_core v0.2.0</div>
</body></html>
HTML

    (cd "$tmp" && git add website/index.html \
        && git -c commit.gpgsign=false commit -q -m "seed prerelease-residue index.html")

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "M10: STRAY check catches prerelease residue 'v0.2.0-rc.1' with VERSION=0.2.0 (rc=$rc)"
    else
        fail "M10: STRAY substring filter silently dropped 'v0.2.0-rc.1' (regression)"
        head -30 "$log" | sed 's/^/      | /' >&2
    fi

    if grep -q "v0.2.0-rc.1" "$log"; then
        pass "M10: diagnostic names the stale prerelease token"
    else
        fail "M10: diagnostic should include the stale token"
        tail -20 "$log" | sed 's/^/      | /' >&2
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 11 — appcast cross-check: before replacing website/appcast.xml the
# script must verify the freshly generated feed actually advertises the
# release being published — enclosure URL exactly
# https://github.com/conjfrnk/blackbird/releases/download/v<version>/Blackbird-<version>.dmg
# and <sparkle:shortVersionString> == <version>. Simulate a buggy
# make-appcast.sh that IGNORES its inputs and emits a feed for a
# different DMG (0.9.9). publish-update.sh must abort: non-zero exit,
# pre-existing website/appcast.xml byte-identical, nothing committed,
# and website/deploy.sh never run.
# ---------------------------------------------------------------------------

case_appcast_crosscheck_wrong_feed() {
    local tmp; tmp="$(mk_tmp bb-pub-11)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"

    # codesign --display stub with the pinned Team ID so verify_dmg
    # passes and the run reaches the appcast-regeneration stage.
    cat >"$tmp/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
mode=""
for arg in "$@"; do
    case "$arg" in
        --display) mode="display" ;;
    esac
done
case "$mode" in
    display)
        cat <<'EOF'
Executable=/path/to/Blackbird.dmg
TeamIdentifier=F2B95Q4CT8
EOF
        ;;
esac
exit 0
STUB
    chmod +x "$tmp/stub-bin/codesign"

    # Seed a rewritable index.html (all three stale anchors) so the
    # website-rewrite step — wherever it sits relative to the appcast
    # regeneration — can't be the thing that aborts the run.
    cat >"$tmp/website/index.html" <<'HTML'
<!doctype html>
<html><head>
<script type="application/ld+json">
{"softwareVersion": "0.1.15"}
</script>
</head>
<body>
<div class="reqs">Apple Silicon and Intel · v0.1.15</div>
<div class="row dim">Compiling blackbird_core v0.1.15</div>
</body></html>
HTML
    (cd "$tmp" && git add website/index.html \
        && git -c commit.gpgsign=false commit -q -m "seed index.html")

    # The buggy make-appcast.sh: exits 0 but advertises Blackbird-0.9.9.dmg
    # with shortVersionString 0.9.9, regardless of APPCAST_DMG/version.
    cat >"$tmp/scripts/make-appcast.sh" <<'STUB'
#!/usr/bin/env bash
BASE="${APPCAST_BASE_URL:-https://github.com/conjfrnk/blackbird/releases/download/v0.9.9}"
cat <<XML
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Blackbird</title>
    <description>buggy feed advertising the wrong release</description>
    <item>
      <title>Version 0.9.9</title>
      <sparkle:shortVersionString>0.9.9</sparkle:shortVersionString>
      <enclosure url="${BASE%/}/Blackbird-0.9.9.dmg"
                 type="application/x-apple-diskimage" />
    </item>
  </channel>
</rss>
XML
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    # Tripwire deploy.sh — must never run on an aborted publish.
    cat >"$tmp/website/deploy.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: deploy.sh ran despite wrong-feed cross-check" >&2
exit 0
STUB
    chmod +x "$tmp/website/deploy.sh"

    local before_sha before_head
    before_sha="$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')"
    before_head="$(cd "$tmp" && git rev-parse HEAD)"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "cross-check: publish-update.sh aborts on wrong-release feed (rc=$rc)"
    else
        fail "cross-check: publish-update.sh exited 0 despite feed advertising 0.9.9"
        head -30 "$log" | sed 's/^/      | /' >&2
    fi

    local after_sha
    after_sha="$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')"
    if [[ "$after_sha" == "$before_sha" ]]; then
        pass "cross-check: pre-existing website/appcast.xml is byte-identical after abort"
    else
        fail "cross-check: website/appcast.xml was modified despite the abort"
        head -10 "$tmp/website/appcast.xml" | sed 's/^/      | /' >&2
    fi

    local after_head
    after_head="$(cd "$tmp" && git rev-parse HEAD)"
    if [[ "$after_head" == "$before_head" ]]; then
        pass "cross-check: nothing committed to git on abort"
    else
        fail "cross-check: a commit landed despite the abort ($before_head -> $after_head)"
        (cd "$tmp" && git log --oneline -3) | sed 's/^/      | /' >&2
    fi

    if grep -q "TRIPWIRE: deploy.sh ran" "$log"; then
        fail "cross-check: deploy.sh ran despite the abort"
    else
        pass "cross-check: deploy.sh did NOT run on abort"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# Helper for the happy-path cases below — layer the two things a run
# needs to get all the way to git push on top of mk_publish_fixture:
#   * a codesign stub whose --display output carries the pinned Team ID
#     (the fixture default is a bare `exit 0`, which fails verify_dmg),
#   * a committed website/index.html with all three stale version
#     anchors so the rewrite + STRAY steps have something valid to do.
# Mirrors case 8's setup, which is the known-good exit-0 path.
# ---------------------------------------------------------------------------
mk_publish_happy_path() {
    local root="$1"
    cat >"$root/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
mode=""
for arg in "$@"; do
    case "$arg" in
        --display) mode="display" ;;
    esac
done
case "$mode" in
    display)
        cat <<'EOF'
Executable=/path/to/Blackbird.dmg
TeamIdentifier=F2B95Q4CT8
EOF
        ;;
esac
exit 0
STUB
    chmod +x "$root/stub-bin/codesign"

    cat >"$root/website/index.html" <<'HTML'
<!doctype html>
<html><head>
<script type="application/ld+json">
{"softwareVersion": "0.1.15"}
</script>
</head>
<body>
<div class="reqs">Apple Silicon and Intel · v0.1.15</div>
<div class="row dim">Compiling blackbird_core v0.1.15</div>
</body></html>
HTML
    (cd "$root" && git add website/index.html \
        && git -c commit.gpgsign=false commit -q -m "seed index.html")
}

# ---------------------------------------------------------------------------
# CASE 12 — release-notes page. A successful publish of 0.2.0 renders
# CHANGELOG.md's `## [0.2.0] - 2026-01-01` section to
# website/releases/v0.2.0.html — bullets as <li>, a "Blackbird 0.2.0"
# heading and a "Released 2026-01-01" date line — and that file rides in
# the same commit as the appcast so the deployed site never links to a
# page the repo doesn't track.
# ---------------------------------------------------------------------------
case_release_notes_page_written() {
    local tmp; tmp="$(mk_tmp bb-pub-12)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"
    mk_publish_happy_path "$tmp"

    local before_head; before_head="$(cd "$tmp" && git rev-parse HEAD)"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"
    if [[ "$rc" != "0" ]]; then
        fail "release notes: publish-update.sh 0.2.0 should succeed (rc=$rc)"
        tail -30 "$log" | sed 's/^/      | /' >&2
        rm -f "$log"
        return
    fi
    pass "release notes: publish-update.sh 0.2.0 exit 0"

    local page="$tmp/website/releases/v0.2.0.html"
    assert_nonempty_file "$page" "release notes: website/releases/v0.2.0.html written"
    if [[ -s "$page" ]]; then
        local html; html="$(cat "$page")"
        assert_contains "$html" "fixture release" "release notes: page carries the changelog bullet text"
        assert_contains "$html" "<li>" "release notes: bullet rendered as <li>"
        assert_contains "$html" "Blackbird 0.2.0" "release notes: page names 'Blackbird 0.2.0'"
        assert_contains "$html" "Released 2026-01-01" "release notes: page carries 'Released 2026-01-01'"
    fi

    local after_head; after_head="$(cd "$tmp" && git rev-parse HEAD)"
    if [[ "$after_head" != "$before_head" ]]; then
        pass "release notes: publish made a commit"
    else
        fail "release notes: no commit made by publish-update.sh"
    fi
    local committed; committed="$(cd "$tmp" && git show --name-only --format= HEAD)"
    assert_contains "$committed" "website/releases/v0.2.0.html" \
        "release notes: v0.2.0.html is part of the publish commit"
    assert_contains "$committed" "website/appcast.xml" \
        "release notes: appcast.xml is part of the same commit"

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 13 — Homebrew cask bump. When packaging/homebrew/blackbird.rb is
# present, a successful publish rewrites its `version` line to the
# published version and its `sha256` line to the sha256 of the verified
# dist/Blackbird-<version>.dmg, and the cask file rides in the publish
# commit. (Absence of the cask file is the existing cases' default and
# must keep working — they don't seed one.)
# ---------------------------------------------------------------------------
case_homebrew_cask_bumped() {
    local tmp; tmp="$(mk_tmp bb-pub-13)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"
    mk_publish_happy_path "$tmp"

    mkdir -p "$tmp/packaging/homebrew"
    cat >"$tmp/packaging/homebrew/blackbird.rb" <<'RB'
cask "blackbird" do
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/conjfrnk/blackbird/releases/download/v#{version}/Blackbird-#{version}.dmg"
  name "Blackbird"
  app "Blackbird.app"
end
RB
    (cd "$tmp" && git add packaging/homebrew/blackbird.rb \
        && git -c commit.gpgsign=false commit -q -m "seed cask")

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"
    if [[ "$rc" != "0" ]]; then
        fail "cask: publish-update.sh 0.2.0 should succeed with a cask present (rc=$rc)"
        tail -30 "$log" | sed 's/^/      | /' >&2
        rm -f "$log"
        return
    fi
    pass "cask: publish-update.sh 0.2.0 exit 0"

    local cask="$tmp/packaging/homebrew/blackbird.rb"
    local dmg="$tmp/dist/Blackbird-0.2.0.dmg"
    if [[ ! -s "$dmg" ]]; then
        fail "cask: expected verified DMG at dist/Blackbird-0.2.0.dmg to compute the sha256 against"
        rm -f "$log"
        return
    fi
    local expected_sha; expected_sha="$(shasum -a 256 "$dmg" | awk '{print $1}')"

    if grep -qE '^  version "0\.2\.0"$' "$cask"; then
        pass "cask: version line rewritten to \"0.2.0\""
    else
        fail "cask: version line not rewritten to \"0.2.0\""
        grep -n 'version' "$cask" | sed 's/^/      | /' >&2
    fi
    if grep -qE "^  sha256 \"${expected_sha}\"$" "$cask"; then
        pass "cask: sha256 line matches sha256 of dist/Blackbird-0.2.0.dmg"
    else
        fail "cask: sha256 line does not match the DMG's sha256 ($expected_sha)"
        grep -n 'sha256' "$cask" | sed 's/^/      | /' >&2
    fi
    if grep -q "0000000000000000000000000000000000000000000000000000000000000000" "$cask"; then
        fail "cask: placeholder sha256 survived the publish"
    else
        pass "cask: placeholder sha256 gone"
    fi
    # Only those two lines change — the url template / app stanza stay.
    if grep -qF 'url "https://github.com/conjfrnk/blackbird/releases/download/v#{version}/Blackbird-#{version}.dmg"' "$cask" \
        && grep -qF 'app "Blackbird.app"' "$cask"; then
        pass "cask: unrelated stanzas preserved"
    else
        fail "cask: unrelated stanzas were altered"
        cat "$cask" | sed 's/^/      | /' >&2
    fi

    local committed; committed="$(cd "$tmp" && git show --name-only --format= HEAD)"
    assert_contains "$committed" "packaging/homebrew/blackbird.rb" \
        "cask: blackbird.rb is part of the publish commit"
    assert_contains "$committed" "website/appcast.xml" \
        "cask: appcast.xml is in the same commit as the cask"

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 14 — missing CHANGELOG section. If CHANGELOG.md has no
# `## [0.2.0]` heading there is nothing to render the release-notes page
# from, so the publish must abort: non-zero exit, the tracked appcast.xml
# still carries the SENTINEL (not replaced), no commit, and deploy.sh
# never runs.
# ---------------------------------------------------------------------------
case_changelog_section_missing_aborts() {
    local tmp; tmp="$(mk_tmp bb-pub-14)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"
    mk_publish_happy_path "$tmp"

    # Replace the seeded changelog with one that has every section BUT
    # 0.2.0 — a near-miss (0.2.1) guards against a substring match.
    cat >"$tmp/CHANGELOG.md" <<'MD'
# Changelog

## [0.2.1] - 2026-01-02

### Fixed
- not the section being published

## [0.1.9] - 2025-12-30

### Fixed
- older fixture release
MD

    cat >"$tmp/website/deploy.sh" <<'STUB'
#!/usr/bin/env bash
echo "TRIPWIRE: deploy.sh ran despite missing changelog section" >&2
exit 0
STUB
    chmod +x "$tmp/website/deploy.sh"

    local before_head; before_head="$(cd "$tmp" && git rev-parse HEAD)"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"

    if [[ "$rc" != "0" ]]; then
        pass "changelog gate: publish-update.sh refuses with no ## [0.2.0] section (rc=$rc)"
    else
        fail "changelog gate: publish-update.sh exited 0 with no ## [0.2.0] section"
        head -30 "$log" | sed 's/^/      | /' >&2
    fi

    if grep -q "SENTINEL_GOOD_APPCAST_DO_NOT_TRUNCATE" "$tmp/website/appcast.xml"; then
        pass "changelog gate: tracked appcast.xml not replaced"
    else
        fail "changelog gate: website/appcast.xml was replaced despite the abort"
        head -10 "$tmp/website/appcast.xml" | sed 's/^/      | /' >&2
    fi

    local after_head; after_head="$(cd "$tmp" && git rev-parse HEAD)"
    if [[ "$after_head" == "$before_head" ]]; then
        pass "changelog gate: no commit made"
    else
        fail "changelog gate: a commit landed despite the abort"
        (cd "$tmp" && git log --oneline -3) | sed 's/^/      | /' >&2
    fi

    if grep -q "TRIPWIRE: deploy.sh ran" "$log"; then
        fail "changelog gate: deploy.sh ran despite the abort"
    else
        pass "changelog gate: deploy.sh did NOT run"
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 15 — make-appcast receives APPCAST_RELEASE_NOTES_URL. The feed's
# <sparkle:releaseNotesLink> must point at the rendered page on the live
# site, so publish-update.sh has to hand make-appcast.sh
# APPCAST_RELEASE_NOTES_URL=https://blackbird-terminal.com/releases/v0.2.0.html
# in its environment. Swap the make-appcast stub for one that records the
# variable (or UNSET) into a marker file and otherwise behaves like the
# "ok" stub.
# ---------------------------------------------------------------------------
case_make_appcast_gets_release_notes_url() {
    local tmp; tmp="$(mk_tmp bb-pub-15)"
    trap "rm -rf '$tmp'" RETURN

    mk_publish_fixture "$tmp" "ok"
    mk_publish_happy_path "$tmp"

    local marker="$tmp/stub-bin/release-notes-url.marker"
    cat >"$tmp/scripts/make-appcast.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\${APPCAST_RELEASE_NOTES_URL:-UNSET}" > "$marker"
if [[ -z "\${APPCAST_DMG:-}" ]]; then
    echo "stub make-appcast.sh: APPCAST_DMG not set" >&2
    exit 1
fi
DMG_NAME="\$(basename "\$APPCAST_DMG")"
VERSION="\$(echo "\$DMG_NAME" | sed -E 's/^Blackbird-(.*)\\.dmg\$/\\1/')"
cat <<XML
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Blackbird</title>
    <description>fixture full appcast</description>
    <item>
      <title>Version \${VERSION}</title>
      <sparkle:version>42</sparkle:version>
      <sparkle:shortVersionString>\${VERSION}</sparkle:shortVersionString>
      <enclosure url="\${APPCAST_BASE_URL%/}/\${DMG_NAME}"
                 type="application/x-apple-diskimage" />
    </item>
  </channel>
</rss>
XML
exit 0
STUB
    chmod +x "$tmp/scripts/make-appcast.sh"

    local log; log="$(mktemp)"
    local rc; rc="$(run_publish_update "$tmp" 0.2.0 "$log")"
    echo "    info: publish-update rc=$rc"

    if [[ -s "$marker" ]]; then
        pass "release-notes URL: make-appcast.sh was invoked"
        local seen; seen="$(cat "$marker")"
        assert_eq "$seen" "https://blackbird-terminal.com/releases/v0.2.0.html" \
            "release-notes URL: APPCAST_RELEASE_NOTES_URL points at the live v0.2.0 page"
    else
        fail "release-notes URL: make-appcast.sh never ran (no marker written)"
        tail -30 "$log" | sed 's/^/      | /' >&2
    fi

    rm -f "$log"
}

# ---------------------------------------------------------------------------
# CASE 16 — a release without its debug symbols must not reach users: its crash
# reports could never be decoded (v1.0.0 shipped that way).
# ---------------------------------------------------------------------------

case_missing_symbols_blocks_publish() {
    local tmp; tmp="$(mk_tmp bb-pub-16)"
    trap "rm -rf '$tmp'" RETURN
    mk_publish_fixture "$tmp" "ok"

    local before_sha log rc
    before_sha="$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')"
    log="$(mktemp)"
    rc="$(NO_SYMBOLS=1 run_publish_update "$tmp" 0.2.0 "$log")"

    assert_ne "$rc" "0" "missing symbols: publish-update.sh refuses"
    if grep -qF "Blackbird-0.2.0-dSYMs.zip" "$log"; then
        pass "missing symbols: the message names the missing file"
    else
        fail "missing symbols: the message does not name Blackbird-0.2.0-dSYMs.zip"
        tail -10 "$log" | sed 's/^/      | /' >&2
    fi
    assert_eq "$(shasum -a 256 "$tmp/website/appcast.xml" | awk '{print $1}')" "$before_sha" \
        "missing symbols: the live feed is untouched"
    if [[ -e "$tmp/dist/Blackbird-0.2.0.dmg" ]]; then
        fail "missing symbols: refused only after downloading the DMG"
    else
        pass "missing symbols: refused before downloading the DMG"
    fi
    rm -f "$log"
}

case_atomic_appcast
case_arg_validation
case_push_then_deploy
case_verify_spctl_reject
case_verify_wrong_team_id
case_verify_stapler_reject
case_verify_format_change
case_jsonld_softwareversion_rewritten
case_jsonld_softwareversion_stray_guard
case_stray_check_prerelease_substring
case_appcast_crosscheck_wrong_feed
case_release_notes_page_written
case_homebrew_cask_bumped
case_changelog_section_missing_aborts
case_make_appcast_gets_release_notes_url
case_missing_symbols_blocks_publish

test_end
