#!/usr/bin/env bash
#
# Contract tests for scripts/package-dsyms.sh and for release.sh calling it.
#
# v1.0.0 shipped and its debug symbols were thrown away, so crash reports
# from it cannot be decoded. Only dwarfdump (plus release.sh's build and
# signing tools) is stubbed; zipping and unzipping are real.

set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

test_start "package_dsyms_test.sh"

SCRIPT="$(script_path package-dsyms.sh)"
if [[ ! -x "$SCRIPT" ]]; then
    fail "scripts/package-dsyms.sh is missing or not executable"
    test_end
fi

ROOT="$(mk_tmp bb-dsyms)"
trap 'rm -rf "$ROOT"' EXIT

ARM="6E73343C-1DB5-3AF2-AA10-4018BD6BF7D7"
X86="0B9A2D51-7C3E-3F18-9D44-52E1A7C0F6B3"
OTHER="F1D2C3B4-A596-3877-8695-A4B3C2D1E0F9"
SPARKLE="2C4E6A80-1357-39BD-8F02-46810ACE1357"
VERSION="9.9.9"

# ---------------------------------------------------------------------------
# Fixtures and stubs
# ---------------------------------------------------------------------------

# Fixture "binaries" are text: one "<uuid> <arch>" per line.
#
# The stub never writes to stderr, so a message can only come from the script
# under test. A path containing $BB_TEST_DWARFDUMP_FAIL prints its UUIDs and
# then fails, which a status lost in a pipe would hide.
mk_dwarfdump_stub() {
    mkdir -p "$1"
    cat >"$1/dwarfdump" <<'STUB'
#!/usr/bin/env bash
want_uuid=0
rc=0
files=()
for arg in "$@"; do
    case "$arg" in
        --uuid|-u) want_uuid=1 ;;
        -*) ;;
        *)
            # The real tool looks inside a .dSYM bundle.
            if [[ -d "$arg" ]]; then
                files+=("$arg"/Contents/Resources/DWARF/*)
            else
                files+=("$arg")
            fi
            ;;
    esac
done
[[ "$want_uuid" == 1 && ${#files[@]} -gt 0 ]] || exit 1
for f in "${files[@]}"; do
    [[ -f "$f" ]] || { rc=1; continue; }
    while read -r uuid arch; do
        printf 'UUID: %s (%s) %s\n' "$uuid" "$arch" "$f"
    done <"$f"
    if [[ -n "${BB_TEST_DWARFDUMP_FAIL:-}" && "$f" == *"$BB_TEST_DWARFDUMP_FAIL"* ]]; then
        rc=1
    fi
done
exit "$rc"
STUB
    chmod +x "$1/dwarfdump"
}

STUBS="$ROOT/stub-bin"
mk_dwarfdump_stub "$STUBS"

app_binary() { echo "$1/Blackbird.app/Contents/MacOS/Blackbird"; }
app_dsym() { echo "$1/Blackbird.xcarchive/dSYMs/Blackbird.app.dSYM"; }
sparkle_dsym() { echo "$1/Blackbird.xcarchive/dSYMs/Sparkle.framework.dSYM"; }

# mk_dsym <bundle> <binary-name> <uuid-line>...
mk_dsym() {
    local bundle="$1" name="$2"
    shift 2
    mkdir -p "$bundle/Contents/Resources/DWARF"
    echo "plist for $name" >"$bundle/Contents/Info.plist"
    printf '%s\n' "$@" >"$bundle/Contents/Resources/DWARF/$name"
}

# A matching archive and app under $1.
mk_fixture() {
    local dir="$1"
    local app="$dir/Blackbird.app"
    mk_dsym "$(app_dsym "$dir")" Blackbird "$ARM arm64" "$X86 x86_64"
    mk_dsym "$(sparkle_dsym "$dir")" Sparkle "$SPARKLE arm64"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/Sparkle.framework"
    printf '%s\n' "$ARM arm64" "$X86 x86_64" >"$(app_binary "$dir")"
    cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>9999</string>
</dict>
</plist>
PLIST
}

# Sets RC, OUT and ERR.
run_pkg() {
    RC=0
    PATH="$STUBS:$PATH" bash "$SCRIPT" "$@" >"$ROOT/out" 2>"$ROOT/err" || RC=$?
    OUT="$(cat "$ROOT/out")"
    ERR="$(cat "$ROOT/err")"
}

pack() {
    run_pkg "$1/Blackbird.xcarchive" "$1/Blackbird.app" "$1/out.zip"
}

# assert_same_in_zip <unzipped-dir> <source-bundle> <path-in-bundle> <label>
# The folder the bundles sit in inside the zip is not part of the contract.
assert_same_in_zip() {
    local unzipped="$1" bundle="$2" file="$3" label="$4" found
    found="$(find "$unzipped" -type d -name "$(basename "$bundle")" -not -path '*/__MACOSX/*')"
    if [[ -n "$found" ]] && cmp -s "$found/$file" "$bundle/$file"; then
        pass "$label"
    else
        fail "$label: $(basename "$bundle")/$file is missing or different (found: '$found')"
    fi
}

# assert_zip_holds_dsyms <zip> <fixture-dir> <label>
assert_zip_holds_dsyms() {
    local zip="$1" dir="$2" label="$3"
    local unzipped="$dir/unzipped"
    if ! unzip -tqq "$zip" >/dev/null 2>&1; then
        fail "$label: '$zip' is missing or not a valid zip"
        return 0
    fi
    rm -rf "$unzipped"
    unzip -qq "$zip" -d "$unzipped"
    assert_same_in_zip "$unzipped" "$(app_dsym "$dir")" \
        Contents/Resources/DWARF/Blackbird "$label: Blackbird symbols are in the zip"
    assert_same_in_zip "$unzipped" "$(app_dsym "$dir")" \
        Contents/Info.plist "$label: the whole bundle is in the zip"
    assert_same_in_zip "$unzipped" "$(sparkle_dsym "$dir")" \
        Contents/Resources/DWARF/Sparkle "$label: Sparkle symbols are in the zip"
}

assert_packed() {
    local dir="$1" label="$2"
    assert_exit_code "$RC" 0 "$label: succeeds"
    [[ "$RC" == 0 ]] || printf '%s\n' "$ERR" | sed 's/^/      | /' >&2
    assert_zip_holds_dsyms "$dir/out.zip" "$dir" "$label"
}

# A fixture that packs before a case breaks it, so the refusal that follows
# has one cause. It leaves a zip behind, which the refusal must remove.
mk_packed_fixture() {
    mk_fixture "$1"
    pack "$1"
    if [[ "$RC" == 0 && -s "$1/out.zip" ]]; then
        pass "control: $(basename "$1") packs before it is broken"
    else
        fail "control: $(basename "$1") should pack before it is broken (rc=$RC)"
    fi
}

assert_refused() {
    local dir="$1" label="$2"
    assert_ne "$RC" 0 "$label: exits non-zero"
    assert_ne "$ERR" "" "$label: says why on stderr"
    assert_file_missing "$dir/out.zip" "$label: leaves no zip"
}

# ---------------------------------------------------------------------------
# Packing
# ---------------------------------------------------------------------------

case_matching() {
    local dir="$ROOT/matching"
    mk_fixture "$dir"
    pack "$dir"
    assert_packed "$dir" "matching UUIDs"
}

case_extra_and_reordered_uuids() {
    local dir="$ROOT/reordered"
    mk_fixture "$dir"
    mk_dsym "$(app_dsym "$dir")" Blackbird "$OTHER arm64e" "$X86 x86_64" "$ARM arm64"
    pack "$dir"
    assert_packed "$dir" "extra and reordered dSYM UUIDs"
}

case_spaces_in_paths() {
    local dir="$ROOT/with spaces/my build"
    mk_fixture "$dir"
    pack "$dir"
    assert_packed "$dir" "paths with spaces"
}

case_relative_paths() {
    local dir="$ROOT/relative"
    mk_fixture "$dir"
    pushd "$dir" >/dev/null
    run_pkg Blackbird.xcarchive Blackbird.app out.zip
    popd >/dev/null
    assert_packed "$dir" "relative paths"
}

case_stale_zip_replaced() {
    local dir="$ROOT/stale"
    mk_fixture "$dir"
    echo "from an older release" >"$dir/stale-entry.txt"
    (cd "$dir" && zip -q out.zip stale-entry.txt)
    pack "$dir"
    assert_packed "$dir" "stale zip"
    local listing
    listing="$(unzip -l "$dir/out.zip" 2>&1 || true)"
    assert_not_contains "$listing" "stale-entry.txt" "stale zip: replaced, not appended to"
}

# ---------------------------------------------------------------------------
# Refusing
# ---------------------------------------------------------------------------

case_missing_uuid() {
    local dir="$ROOT/no-x86_64"
    mk_packed_fixture "$dir"
    mk_dsym "$(app_dsym "$dir")" Blackbird "$ARM arm64" "$OTHER x86_64"
    pack "$dir"
    assert_refused "$dir" "x86_64 UUID missing"
    assert_contains "$ERR" "$X86" "x86_64 UUID missing: stderr names it"

    dir="$ROOT/no-arm64"
    mk_packed_fixture "$dir"
    mk_dsym "$(app_dsym "$dir")" Blackbird "$OTHER arm64" "$X86 x86_64"
    pack "$dir"
    assert_refused "$dir" "arm64 UUID missing"
    assert_contains "$ERR" "$ARM" "arm64 UUID missing: stderr names it"
}

# Only Blackbird.app.dSYM counts, not a match in some other bundle.
case_uuid_in_wrong_dsym() {
    local dir="$ROOT/wrong-dsym"
    mk_packed_fixture "$dir"
    mk_dsym "$(app_dsym "$dir")" Blackbird "$ARM arm64"
    mk_dsym "$(sparkle_dsym "$dir")" Sparkle "$SPARKLE arm64" "$X86 x86_64"
    pack "$dir"
    assert_refused "$dir" "UUID only in Sparkle's dSYM"
    assert_contains "$ERR" "$X86" "UUID only in Sparkle's dSYM: stderr names it"
}

case_missing_inputs() {
    local dir="$ROOT/no-dsym"
    mk_packed_fixture "$dir"
    rm -rf "$(app_dsym "$dir")"
    pack "$dir"
    assert_refused "$dir" "Blackbird.app.dSYM missing"

    dir="$ROOT/no-binary"
    mk_packed_fixture "$dir"
    rm "$(app_binary "$dir")"
    pack "$dir"
    assert_refused "$dir" "app binary missing"
}

# An empty list must not count as "all matched".
case_no_app_uuids() {
    local dir="$ROOT/no-uuids"
    mk_packed_fixture "$dir"
    : >"$(app_binary "$dir")"
    pack "$dir"
    assert_refused "$dir" "app binary without UUIDs"
}

case_dwarfdump_fails() {
    local dir="$ROOT/dwarfdump-app"
    mk_packed_fixture "$dir"
    export BB_TEST_DWARFDUMP_FAIL="/Contents/MacOS/"
    pack "$dir"
    unset BB_TEST_DWARFDUMP_FAIL
    assert_refused "$dir" "dwarfdump fails on the app"

    dir="$ROOT/dwarfdump-dsym"
    mk_packed_fixture "$dir"
    export BB_TEST_DWARFDUMP_FAIL="Blackbird.app.dSYM"
    pack "$dir"
    unset BB_TEST_DWARFDUMP_FAIL
    assert_refused "$dir" "dwarfdump fails on the dSYM"
}

assert_usage_error() {
    local text
    text="$(printf '%s\n%s' "$OUT" "$ERR" | tr '[:upper:]' '[:lower:]')"
    assert_exit_code "$RC" 2 "$1"
    assert_contains "$text" "usage" "$1: prints usage"
}

case_argument_count() {
    local dir="$ROOT/args"
    mk_fixture "$dir"
    run_pkg
    assert_usage_error "no arguments"
    run_pkg "$dir/Blackbird.xcarchive" "$dir/Blackbird.app"
    assert_usage_error "two arguments"
    run_pkg "$dir/Blackbird.xcarchive" "$dir/Blackbird.app" "$dir/out.zip" extra
    assert_usage_error "four arguments"
}

# ---------------------------------------------------------------------------
# release.sh
# ---------------------------------------------------------------------------

# A copied tree under $1. The xcodebuild stub "builds" by copying
# $1/prebuilt, so a case can break the app or the archive first.
mk_release_fixture() {
    local root="$1"
    mkdir -p "$root/scripts" "$root/stub-bin"
    cp "$BB_REPO_ROOT/scripts/release.sh" "$SCRIPT" \
        "$BB_REPO_ROOT/scripts/ExportOptions.plist" "$root/scripts/"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$root/scripts/build-core.sh"
    cat >"$root/project.yml" <<'YAML'
name: Blackbird
targets:
  Blackbird:
    settings:
      base:
        DEVELOPMENT_TEAM: F2B95Q4CT8
YAML
    mk_fixture "$root/prebuilt"
    mk_dwarfdump_stub "$root/stub-bin"

    cat >"$root/stub-bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
prebuilt="$(cd "$(dirname "$0")/../prebuilt" && pwd)"
export_mode=0 archive_path="" export_path="" prev=""
for arg in "$@"; do
    [[ "$arg" == "-exportArchive" ]] && export_mode=1
    [[ "$prev" == "-archivePath" ]] && archive_path="$arg"
    [[ "$prev" == "-exportPath" ]] && export_path="$arg"
    prev="$arg"
done
if [[ "$export_mode" == 1 ]]; then
    mkdir -p "$export_path"
    cp -R "$prebuilt/Blackbird.app" "$export_path/Blackbird.app"
elif [[ -n "$archive_path" ]]; then
    cp -R "$prebuilt/Blackbird.xcarchive" "$archive_path"
fi
STUB

    cat >"$root/stub-bin/codesign" <<'STUB'
#!/usr/bin/env bash
echo "TeamIdentifier=F2B95Q4CT8" >&2
STUB

    # `hdiutil create ... <dmg>`: the DMG path comes last.
    cat >"$root/stub-bin/hdiutil" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do last="$arg"; done
echo "fake dmg" >"$last"
STUB
    chmod +x "$root"/stub-bin/* "$root"/scripts/*.sh
}

# Sets RC and OUT (stdout and stderr together).
run_release() {
    local root="$1"
    RC=0
    (
        cd "$root"
        export PATH="$root/stub-bin:$PATH"
        unset DEVELOPER_ID APPLE_ID APP_SPECIFIC_PASSWORD TEAM_ID
        bash "$root/scripts/release.sh"
    ) >"$ROOT/out" 2>&1 || RC=$?
    OUT="$(cat "$ROOT/out")"
}

case_release_keeps_dsyms() {
    local root="$ROOT/release-ok"
    mk_release_fixture "$root"
    run_release "$root"
    assert_exit_code "$RC" 0 "release.sh with matching dSYMs"
    [[ "$RC" == 0 ]] || printf '%s\n' "$OUT" | tail -20 | sed 's/^/      | /' >&2
    assert_file_exists "$root/dist/Blackbird-$VERSION.dmg" "release.sh makes the DMG"
    assert_zip_holds_dsyms "$root/dist/Blackbird-$VERSION-dSYMs.zip" "$root/prebuilt" "release.sh"
}

case_release_stops_on_mismatch() {
    local root="$ROOT/release-mismatch"
    mk_release_fixture "$root"
    printf '%s\n' "$ARM arm64" "$OTHER x86_64" >"$(app_binary "$root/prebuilt")"
    run_release "$root"
    assert_ne "$RC" 0 "release.sh fails when the dSYMs do not match"
    assert_contains "$OUT" "$OTHER" "release.sh shows the missing UUID"
    assert_eq "$(find "$root" -name '*.dmg')" "" "release.sh makes no DMG on a mismatch"
    assert_eq "$(find "$root" -name '*.zip')" "" "release.sh leaves no dSYM zip on a mismatch"
}

case_matching
case_extra_and_reordered_uuids
case_spaces_in_paths
case_relative_paths
case_stale_zip_replaced
case_missing_uuid
case_uuid_in_wrong_dsym
case_missing_inputs
case_no_app_uuids
case_dwarfdump_fails
case_argument_count
case_release_keeps_dsyms
case_release_stops_on_mismatch

test_end
